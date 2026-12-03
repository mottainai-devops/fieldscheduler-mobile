import 'dart:convert';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;
import 'package:field_worker_app/services/database.dart';
import 'package:field_worker_app/services/lot_cache.dart';
import 'package:field_worker_app/services/pickup_contract.dart';
import 'package:field_worker_app/services/pickup_queue.dart';
import 'package:field_worker_app/widgets/pickup_plan_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> fixture(
        {String type = 'PAYT - Residential',
        String plan = 'res-2000',
        String bin = 'Wheelie Bin 240L',
        String mode = 'PAYT',
        String base = 'low'}) =>
    {
      'customerType': type,
      'billingMode': mode,
      'lotCode': 'SYN-001',
      'submittedFrom': 'FieldWorker',
      'binType': bin,
      'wheelieBinType': 'Residential',
      'binQuantity': '1',
      'socioClass': base,
      'pricingPlanId': plan,
      'pricingPlanVersion': 't64-pricing-v1',
    };

Future<Database> legacyDb() async {
  final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
  await db.execute('''CREATE TABLE pending_pickups (
    id INTEGER PRIMARY KEY AUTOINCREMENT, route_id INTEGER NOT NULL,
    customer_id INTEGER NOT NULL, customer_name TEXT NOT NULL DEFAULT '',
    lot_code TEXT NOT NULL DEFAULT '', webhook_url TEXT NOT NULL,
    payload_json TEXT NOT NULL, before_photo TEXT NOT NULL, after_photo TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','failed')),
    attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT, enqueued_at INTEGER NOT NULL)''');
  return db;
}

Map<String, dynamic> legacyRow(Map<String, dynamic> payload,
        {String status = 'pending'}) =>
    {
      'route_id': 1,
      'customer_id': 2,
      'customer_name': 'Synthetic Customer',
      'lot_code': 'SYN-001',
      'webhook_url': 'https://fixture.invalid/no-call',
      'payload_json': jsonEncode(payload),
      'before_photo': '/synthetic/before.jpg',
      'after_photo': '/synthetic/after.jpg',
      'status': status,
      'attempts': 3,
      'last_error': 'Synthetic delivery error',
      'enqueued_at': 123,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('explicit PAYT contract', () {
    for (final base in ['low', 'medium', 'high', 'other']) {
      for (final plan in ['res-2000', 'res-3000']) {
        test('$plan available without rewriting base $base', () {
          final input = fixture(plan: plan, base: base);
          final fields = PickupContract.forNewQueue(input);
          expect(PickupContract.quarantineReason(fields), isNull);
          expect(PickupContract.wireFields(fields)['socioClass'], base);
          expect(input.containsKey('clientEventId'), isFalse);
        });
      }
    }
    for (final type in ['PAYT - Commercial', 'PAYT - Business']) {
      for (final plan in ['com-240-6000', 'com-240-8000']) {
        test('$type supports $plan, not residential fallback', () {
          final fields =
              PickupContract.forNewQueue(fixture(type: type, plan: plan));
          expect(PickupContract.quarantineReason(fields), isNull);
          final wrong = {...fields, 'pricingPlanId': 'res-2000'};
          expect(PickupContract.quarantineReason(wrong), isNotNull);
        });
      }
    }
    for (final bin in ['Wheelie Bin 120L', '10CBM Skip', '240', 'unknown']) {
      test('both commercial plans refuse unconfirmed $bin', () {
        for (final plan in ['com-240-6000', 'com-240-8000']) {
          final fields = PickupContract.forNewQueue(
              fixture(type: 'PAYT - Business', plan: plan, bin: bin));
          expect(PickupContract.quarantineReason(fields), isNotNull);
        }
      });
    }
    for (final mode in ['MONTHLY', 'FIXED']) {
      test('$mode has no PAYT selector or plan requirement', () {
        final input = fixture(type: '$mode billing', mode: mode)
          ..remove('pricingPlanId')
          ..remove('pricingPlanVersion');
        final fields = PickupContract.forNewQueue(input);
        expect(
            PickupContract.availablePlans(
                customerType: '$mode billing',
                binType: '10CBM Skip',
                wheelieType: ''),
            isEmpty);
        expect(PickupContract.quarantineReason(fields), isNull);
        expect(
            PickupContract.quarantineReason(
                {...fields, 'pricingPlanId': 'res-3000'}),
            isNotNull);
      });
    }
    test('missing plan and existing tier never auto-upgrade', () {
      final input = fixture()
        ..remove('pricingPlanId')
        ..remove('pricingPlanVersion');
      final fields = PickupContract.forNewQueue(input);
      expect(PickupContract.quarantineReason(fields), isNotNull);
      expect(fields.containsKey('pricingPlanId'), isFalse);
    });
    test('UUID v4 is unique per new event and exact across wire retries', () {
      final first = PickupContract.forNewQueue(fixture());
      final second = PickupContract.forNewQueue(first);
      expect(first['clientEventId'], isNot(second['clientEventId']));
      final encoded = jsonEncode(first);
      final retry = jsonDecode(encoded) as Map<String, dynamic>;
      expect(
          PickupContract.wireFields(first), PickupContract.wireFields(retry));
      expect(jsonEncode(retry), encoded);
    });
    test(
        'invalid version, amount, canonical lot, channel and quantity fail closed',
        () {
      final fields = PickupContract.forNewQueue(fixture());
      for (final mutation in [
        {'pricingPlanVersion': 'stale'},
        {'amount': '8000'},
        {'lotCode': '001'},
        {'channel': 'invented'},
        {'binQuantity': '0'},
        {'binQuantity': '1.5'},
        {'billingMode': 'unknown'},
        {'billingMode': 'MONTHLY'},
        {'pricingPlanId': 'unknown'},
      ]) {
        expect(PickupContract.quarantineReason({...fields, ...mutation}),
            isNotNull,
            reason: '$mutation');
      }
      final wire = PickupContract.wireFields(fields);
      expect(wire['billingMode'], 'PAYT');
      expect(wire['channel'], 'field-scheduler-mobile');
      expect(wire.keys, isNot(contains('amount')));
      expect(wire['pricingPlanId'], 'res-2000');
      expect(wire['pricingPlanVersion'], 't64-pricing-v1');
    });
  });

  group('real SQLite queue', () {
    test(
        'v2 migration retains payload, attempt state and files, holds every legacy row',
        () async {
      final db = await legacyDb();
      final rows = [
        legacyRow({'customerType': 'PAYT - Residential', 'socioClass': 'low'}),
        legacyRow({'customerType': 'Monthly Billing'}, status: 'failed')
      ];
      for (final row in rows) {
        await db.insert('pending_pickups', row);
      }
      await AppDatabase.migratePickupContract(db);
      final store = AppDatabase.forTesting(db);
      expect(await store.getPendingPickups(), isEmpty);
      final retained = await store.getFailedPickups();
      expect(retained, hasLength(2));
      for (var index = 0; index < rows.length; index++) {
        for (final key in [
          'payload_json',
          'before_photo',
          'after_photo',
          'attempts',
          'enqueued_at',
          'webhook_url'
        ]) {
          expect(retained[index][key], rows[index][key]);
        }
        expect(retained[index]['quarantine_reason'], isNotNull);
        final payload =
            jsonDecode(retained[index]['payload_json'] as String) as Map;
        expect(payload.containsKey('pricingPlanId'), isFalse);
        expect(payload.containsKey('clientEventId'), isFalse);
      }
      final queue = PickupQueue.forTesting(store);
      await queue.resetForRetry(retained.first['id'] as int);
      expect(await store.getPendingPickups(), isEmpty);
      queue.dispose();
      await db.close();
    });
    test(
        'actual enqueue persists identity and plan unchanged through retry-state updates',
        () async {
      final db = await legacyDb();
      await AppDatabase.migratePickupContract(db);
      final store = AppDatabase.forTesting(db);
      final queue = PickupQueue.forTesting(store);
      final id = await queue.enqueue(
          routeId: 1,
          customerId: 2,
          customerName: 'Synthetic Customer',
          lotCode: 'SYN-001',
          payload: fixture(),
          beforePath: '/synthetic/before.jpg',
          afterPath: '/synthetic/after.jpg',
          webhookUrl: 'https://fixture.invalid/no-call');
      final initial = (await store.getPendingPickups()).single['payload_json'];
      await store.updatePickupStatus(id,
          status: 'failed', attempts: 5, lastError: 'Synthetic error');
      await store.updatePickupStatus(id,
          status: 'pending', attempts: 0, lastError: null);
      final row = (await store.getPendingPickups()).single;
      expect(row['payload_json'], initial);
      expect(row['last_error'], isNull);
      final wire = PickupContract.wireFields(jsonDecode(initial as String));
      expect(wire['clientEventId'], isNotEmpty);
      expect(wire['pricingPlanId'], 'res-2000');
      expect(wire['socioClass'], 'low');
      queue.dispose();
      await db.close();
    });
    test('new existing tier held without altering base class or assigning plan',
        () async {
      final db = await legacyDb();
      await AppDatabase.migratePickupContract(db);
      final store = AppDatabase.forTesting(db);
      final queue = PickupQueue.forTesting(store);
      final input = fixture(base: 'low')
        ..remove('pricingPlanId')
        ..remove('pricingPlanVersion');
      final id = await queue.enqueue(
          routeId: 1,
          customerId: 2,
          customerName: 'Synthetic Customer',
          lotCode: 'SYN-001',
          payload: input,
          beforePath: '/synthetic/before.jpg',
          afterPath: '/synthetic/after.jpg',
          webhookUrl: 'https://fixture.invalid/no-call');
      expect(await store.quarantineReason(id), isNotNull);
      expect(await store.getPendingPickups(), isEmpty);
      final held = jsonDecode(
              (await store.getFailedPickups()).single['payload_json'] as String)
          as Map;
      expect(held['socioClass'], 'low');
      expect(held.containsKey('pricingPlanId'), isFalse);
      queue.dispose();
      await db.close();
    });
  });

  test(
      'actual flush and manual retry preserve multipart identity and plan without real HTTP',
      () async {
    final db = await legacyDb();
    await AppDatabase.migratePickupContract(db);
    final store = AppDatabase.forTesting(db);
    final directory =
        await Directory.systemTemp.createTemp('synthetic-pickup-');
    final photo = await File('${directory.path}/fixture.jpg')
        .writeAsBytes([255, 216, 255, 217]);
    final sent = <Map<String, String>>[];
    final queue = PickupQueue.forTesting(store,
        connectivity: () async => [ConnectivityResult.wifi],
        readToken: () async => 'synthetic-test-token',
        send: (request) async {
          expect(
              request.headers['Authorization'], 'Bearer synthetic-test-token');
          expect(request.files.map((file) => file.field).toList(),
              ['firstPhoto', 'secondPhoto']);
          sent.add(Map.from(request.fields));
          return http.StreamedResponse(Stream.value(<int>[]), 503);
        });
    final id = await queue.enqueue(
        routeId: 1,
        customerId: 2,
        customerName: 'Synthetic Customer',
        lotCode: 'SYN-001',
        payload: fixture(plan: 'res-3000'),
        beforePath: photo.path,
        afterPath: photo.path,
        webhookUrl: 'https://fixture.invalid/no-call');
    final original = (await store.getPendingPickups()).single['payload_json'];
    await queue.flush();
    await store.updatePickupStatus(id, status: 'failed', attempts: 5);
    await queue.resetForRetry(id);
    expect(sent, hasLength(2));
    expect(sent.first, sent.last);
    expect(sent.first['billingMode'], 'PAYT');
    expect(sent.first['channel'], 'field-scheduler-mobile');
    expect(sent.first['pricingPlanId'], 'res-3000');
    expect((await store.getPendingPickups()).single['payload_json'], original);
    expect(await photo.exists(), isTrue);
    queue.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
      'actual offline and missing-auth flush send nothing and leave snapshot untouched',
      () async {
    final db = await legacyDb();
    await AppDatabase.migratePickupContract(db);
    final store = AppDatabase.forTesting(db);
    var online = false;
    var sends = 0;
    final queue = PickupQueue.forTesting(store,
        connectivity: () async =>
            [online ? ConnectivityResult.wifi : ConnectivityResult.none],
        readToken: () async => null,
        send: (_) async {
          sends++;
          throw StateError('Must never send');
        });
    await queue.enqueue(
        routeId: 1,
        customerId: 2,
        customerName: 'Synthetic Customer',
        lotCode: 'SYN-001',
        payload: fixture(),
        beforePath: '/synthetic/before.jpg',
        afterPath: '/synthetic/after.jpg',
        webhookUrl: 'https://fixture.invalid/no-call');
    final original = (await store.getPendingPickups()).single;
    await queue.flush();
    online = true;
    await queue.flush();
    expect(sends, 0);
    expect((await store.getPendingPickups()).single, original);
    queue.dispose();
    await db.close();
  });

  test('exact canonical cached lot lookup rejects suffix-only and ambiguity',
      () async {
    SharedPreferences.setMockInitialValues({});
    final cache = LotCache();
    await cache.seedFromLogin([
      {'lotCode': 'SYN-001', 'lotNumber': 1},
      {'lotCode': 'TEST-001', 'lotNumber': 1},
    ]);
    expect(cache.resolveCanonicalCode('SYN-001')['lotCode'], 'SYN-001');
    expect(() => cache.resolveCanonicalCode('001'),
        throwsA(isA<NoAccessibleLotException>()));
    await cache.seedFromLogin([
      {'lotCode': 'SYN-001'},
      {'lotCode': 'SYN-001'}
    ]);
    expect(() => cache.resolveCanonicalCode('SYN-001'),
        throwsA(isA<NoAccessibleLotException>()));
  });

  group('real Flutter pricing UI', () {
    Future<void> render(WidgetTester tester,
            {String type = 'PAYT - Residential',
            String bin = 'Wheelie Bin 240L',
            String? value,
            bool monthly = false,
            ValueChanged<String?>? onChanged}) =>
        tester.pumpWidget(MaterialApp(
            home: Scaffold(
                body: Form(
                    child: PickupPlanSelector(
                        customerType: type,
                        binType: bin,
                        wheelieType: 'Residential',
                        monthly: monthly,
                        value: value,
                        onChanged: onChanged ?? (_) {})))));

    testWidgets(
        'no default selected; both residential choices plus existing tier visible',
        (tester) async {
      String? chosen;
      await render(tester, onChanged: (value) => chosen = value);
      expect(chosen, isNull);
      expect(find.text('Choose a plan — no automatic upgrade'), findsOneWidget);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      expect(find.text('Residential — ₦2,000').last, findsOneWidget);
      expect(find.text('Residential — ₦3,000').last, findsOneWidget);
      expect(find.text('Existing service tier — hold for verification').last,
          findsOneWidget);
      await tester.tap(find.text('Residential — ₦2,000').last);
      await tester.pumpAndSettle();
      expect(chosen, 'res-2000');
    });
    testWidgets(
        'commercial business UI offers both commercial choices despite default wheelie subtype',
        (tester) async {
      await render(tester, type: 'PAYT - Business');
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      expect(find.text('Commercial 240L — ₦6,000').last, findsOneWidget);
      expect(find.text('Commercial 240L — ₦8,000').last, findsOneWidget);
      expect(find.text('Residential — ₦2,000'), findsNothing);
    });
    testWidgets(
        'non-240L commercial bin retains only existing tier and clears stale selection',
        (tester) async {
      await render(tester,
          type: 'PAYT - Commercial', bin: '10CBM Skip', value: 'com-240-8000');
      expect(find.text('Choose a plan — no automatic upgrade'), findsOneWidget);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      expect(find.text('Commercial 240L — ₦8,000'), findsNothing);
      expect(find.text('Commercial 240L — ₦6,000'), findsNothing);
      expect(find.text('Existing service tier — hold for verification').last,
          findsOneWidget);
    });
    testWidgets('monthly and fixed have no PAYT selection controls',
        (tester) async {
      await render(tester, type: 'Monthly Billing');
      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
      await render(tester, type: 'Fixed Billing');
      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
    });
  });
}
