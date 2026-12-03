import 'dart:convert';
import 'dart:io';

import 'package:field_worker_app/services/database.dart';
import 'package:field_worker_app/services/pickup_contract.dart';
import 'package:field_worker_app/services/pickup_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Run with FS_WIRE_OUTPUT=/tmp/r56-fs-wire.json flutter test --no-pub
/// test/export_pickup_wire_test.dart. No HTTP client or application is started.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('export synthetic actual queued multipart fields', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''CREATE TABLE pending_pickups (
      id INTEGER PRIMARY KEY AUTOINCREMENT, route_id INTEGER NOT NULL,
      customer_id INTEGER NOT NULL, customer_name TEXT, lot_code TEXT,
      webhook_url TEXT, payload_json TEXT, before_photo TEXT, after_photo TEXT,
      status TEXT, attempts INTEGER, last_error TEXT,
      quarantine_reason TEXT, enqueued_at INTEGER)''');
    final store = AppDatabase.forTesting(db);
    final queue = PickupQueue.forTesting(store);
    final result = <Map<String, String>>[];
    final lotCode = Platform.environment['FS_WIRE_LOT'] ?? 'SYN-001';
    final cases = <Map<String, String>>[
      {
        'customerType': 'PAYT - Residential',
        'billingMode': 'PAYT',
        'pricingPlanId': 'res-2000'
      },
      {
        'customerType': 'PAYT - Residential',
        'billingMode': 'PAYT',
        'pricingPlanId': 'res-3000'
      },
      {
        'customerType': 'PAYT - Commercial',
        'billingMode': 'PAYT',
        'pricingPlanId': 'com-240-6000'
      },
      {
        'customerType': 'PAYT - Commercial',
        'billingMode': 'PAYT',
        'pricingPlanId': 'com-240-8000'
      },
      {
        'customerType': 'Monthly Billing - Residential',
        'billingMode': 'MONTHLY'
      },
      {
        'customerType': 'Monthly Billing - Commercial',
        'billingMode': 'MONTHLY'
      },
    ];
    for (final entry in cases) {
      final commercial = entry['customerType']!.contains('Commercial');
      final payload = <String, dynamic>{
        ...entry,
        'lotCode': lotCode,
        'buildingId': 'SYNTHETIC-001',
        'customerId': 'SYNTHETIC-001',
        'customerName': 'Synthetic Fixture',
        'binType': 'Wheelie Bin 240L',
        'wheelieBinType': commercial ? 'Commercial' : 'Residential',
        'binQuantity': '1',
        if (!commercial) 'socioClass': 'low',
        if (entry.containsKey('pricingPlanId'))
          'pricingPlanVersion': PickupContract.version,
      };
      final formId = entry['billingMode'] == 'MONTHLY'
          ? 'https://forms.invalid/monthly'
          : 'https://forms.invalid/payt';
      await queue.enqueue(
          routeId: 1,
          customerId: 1,
          customerName: 'Synthetic Fixture',
          lotCode: lotCode,
          payload: payload,
          beforePath: '/synthetic/before.jpg',
          afterPath: '/synthetic/after.jpg',
          webhookUrl: formId);
      final row = (await store.getPendingPickups()).last;
      final fields = PickupContract.wireFields(
          jsonDecode(row['payload_json'] as String) as Map<String, dynamic>);
      result.add({'formId': row['webhook_url'] as String, ...fields});
    }
    expect(result, hasLength(6));
    expect(
        result.map((fields) => fields['clientEventId']).toSet(), hasLength(6));
    expect(result.take(4).map((fields) => fields['pricingPlanId']).toSet(),
        PickupContract.plans.keys.toSet());
    expect(
        result.skip(4).every((fields) => !fields.containsKey('pricingPlanId')),
        isTrue);
    final output = Platform.environment['FS_WIRE_OUTPUT'];
    if (output != null) {
      await File(output).writeAsString(
          '${const JsonEncoder.withIndent('  ').convert(result)}\n');
    }
    queue.dispose();
    await db.close();
  });
}
