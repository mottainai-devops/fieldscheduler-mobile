import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'api_service.dart';
import 'database.dart';
import 'photo_store.dart';
import 'pickup_contract.dart';

/// Thrown by [PickupQueue.enqueue] when the pending queue is at capacity.
class QueueFullException implements Exception {
  final String message;
  const QueueFullException(
      [this.message = 'Queue is full (max 20 pending pickups)']);
  @override
  String toString() => message;
}

/// Singleton queue engine for offline pickup submissions.
///
/// Sub-area 3 (§5.3):
///   - enqueue()        — writes a pending_pickups row; throws QueueFullException
///                        if pending count >= MAX_PENDING (20).
///   - flush()          — walks pending rows in enqueued_at order, submits each
///                        to its resolved webhook_url via MultipartRequest.
///   - resetForRetry()  — resets status='pending', attempts=0, last_error=null
///                        (C5 fix: both status AND attempts reset, not just status).
///
/// Re-entrancy: flush() is guarded by a boolean lock. A second call while a
/// flush is in progress is a no-op (returns immediately).
///
/// 401 handling: on 401, the ApiService interceptor clears the token and
/// redirects to /supervisor-login. flush() breaks out of the loop on 401
/// (no point continuing with no auth); attempts are NOT incremented.
///
/// Network error mid-flush: if connectivity is offline, the loop stops without
/// incrementing attempts. If a real HTTP error, attempts are bumped.
///
/// State machine per row:
///   pending  →  (2xx)   → deleted (+ photo files deleted)
///   pending  →  (401)   → status unchanged, attempts unchanged, loop breaks
///   pending  →  (4xx/5xx or real error) → attempts++; if attempts >= MAX_RETRIES → failed
///   failed   →  resetForRetry() → pending, attempts=0
final pickupQueue = PickupQueue._();

class PickupQueue extends ChangeNotifier {
  PickupQueue._();
  PickupQueue.forTesting(
    AppDatabase database, {
    Future<List<ConnectivityResult>> Function()? connectivity,
    Future<String?> Function()? readToken,
    Future<http.StreamedResponse> Function(http.MultipartRequest)? send,
  })  : _databaseOverride = database,
        _connectivityOverride = connectivity,
        _tokenOverride = readToken,
        _sendOverride = send;
  AppDatabase? _databaseOverride;
  Future<List<ConnectivityResult>> Function()? _connectivityOverride;
  Future<String?> Function()? _tokenOverride;
  Future<http.StreamedResponse> Function(http.MultipartRequest)? _sendOverride;
  AppDatabase get _database => _databaseOverride ?? AppDatabase.instance;
  Future<List<ConnectivityResult>> _connectivity() =>
      _connectivityOverride?.call() ?? Connectivity().checkConnectivity();
  Future<String?> _readToken() =>
      _tokenOverride?.call() ?? ApiService.readSupervisorTokenSafely();

  static const int _maxPending = 20;
  static const int _maxRetries = 5;
  static const _secureStorage = FlutterSecureStorage();

  bool _flushing = false;

  // ── Public counts (reactive) ─────────────────────────────────────────────────

  int _pendingCount = 0;
  int _failedCount = 0;

  int get pendingCount => _pendingCount;
  int get failedCount => _failedCount;

  /// Called once from main() before runApp() to seed initial counts.
  Future<void> init() async => refreshCounts();

  /// Refresh counts from DB and notify listeners.
  Future<void> refreshCounts() async {
    _pendingCount = await _database.countPending();
    _failedCount = await _database.countFailed();
    notifyListeners();
  }

  // ── enqueue ──────────────────────────────────────────────────────────────────

  /// Enqueue a pickup for later submission.
  ///
  /// [payload] is the field bag (Map<String,dynamic>) — photos are NOT included
  /// here; they are stored as file paths in [beforePath] / [afterPath].
  /// [webhookUrl] is stored as a separate column, not inside payload_json.
  ///
  /// Throws [QueueFullException] if pending count >= 20.
  Future<int> enqueue({
    required int routeId,
    required int customerId,
    required String customerName,
    required String lotCode,
    required Map<String, dynamic> payload,
    required String beforePath,
    required String afterPath,
    required String webhookUrl,
  }) async {
    final pending = await _database.getAllQueuedPickups();
    if (pending.length >= _maxPending) {
      throw const QueueFullException();
    }

    final durablePayload = PickupContract.forNewQueue(payload);
    final hold = durablePayload['lotCode'] != lotCode
        ? 'Canonical lot mismatch — hold for reconciliation'
        : PickupContract.quarantineReason(durablePayload);
    final id = await _database.insertPendingPickup({
      'route_id': routeId,
      'customer_id': customerId,
      'customer_name': customerName,
      'lot_code': lotCode,
      'webhook_url': webhookUrl,
      'payload_json': jsonEncode(durablePayload),
      'before_photo': beforePath,
      'after_photo': afterPath,
      'status': hold == null ? 'pending' : 'failed',
      'quarantine_reason': hold,
      'attempts': 0,
      'enqueued_at': DateTime.now().millisecondsSinceEpoch,
    });

    await refreshCounts();
    return id;
  }

  // ── flush ────────────────────────────────────────────────────────────────────

  /// Attempt to submit all pending pickups.
  ///
  /// Re-entrant guard: if already flushing, returns immediately.
  /// Connectivity check: if offline at start, returns immediately.
  Future<void> flush() async {
    if (_flushing) return;
    _flushing = true;

    try {
      // Quick connectivity check before starting the loop
      final connectivity = await _connectivity();
      if (connectivity.contains(ConnectivityResult.none)) return;

      final rows = await _database.getPendingPickups();
      for (final row in rows) {
        final id = row['id'] as int;
        final webhookUrl = row['webhook_url'] as String;
        final payloadJson = row['payload_json'] as String;
        final beforePath = row['before_photo'] as String;
        final afterPath = row['after_photo'] as String;
        final attempts = (row['attempts'] as int?) ?? 0;
        final routeId = row['route_id'] as int;
        final customerId = row['customer_id'] as int;

        try {
          final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
          final hold = payload['lotCode'] != row['lot_code']
              ? 'Canonical lot mismatch — hold for reconciliation'
              : PickupContract.quarantineReason(payload);
          if (hold != null) {
            await _database.quarantinePickup(id, hold);
            continue;
          }
          // Read auth live, but never transmit an unauthenticated pickup.
          final token = await _readToken();
          if (token == null || token.isEmpty) break;

          // The Survey App backend expects submissions at /forms/submit with the
          // webhook URL passed as the `formId` field — NOT as the POST target URI.
          // Posting directly to the webhook URL returns 404 (Route not found).
          // See: https://upwork.kowope.xyz/forms/submit (Survey App api_service.dart)
          const surveyBaseUrl = 'https://upwork.kowope.xyz';
          final uri = Uri.parse('$surveyBaseUrl/forms/submit');
          final req = http.MultipartRequest('POST', uri);

          // Token presence was checked before building the request.
          req.headers['Authorization'] = 'Bearer $token';

          // formId routes the submission to the correct lot/webhook on the backend
          req.fields['formId'] = webhookUrl;

          // Read-only snapshot conversion: never reprice or regenerate identity.
          req.fields.addAll(PickupContract.wireFields(payload));

          // Attach photos using field names expected by /forms/submit:
          // multer only accepts 'firstPhoto' and 'secondPhoto' — any other name
          // triggers MulterError: Unexpected field (HTTP 500).
          // contentType must be set explicitly: without it, http package sends
          // 'application/octet-stream' which fails multer's image-only fileFilter.
          final imageType = MediaType('image', 'jpeg');
          req.files.add(await http.MultipartFile.fromPath(
              'firstPhoto', beforePath,
              contentType: imageType));
          req.files.add(await http.MultipartFile.fromPath(
              'secondPhoto', afterPath,
              contentType: imageType));

          final streamed = await (_sendOverride?.call(req) ?? req.send());
          final response = await http.Response.fromStream(streamed);

          if (response.statusCode == 401) {
            // B6: delegate to ApiService interceptor (clears token, redirects)
            await ApiService.handle401FromQueue();
            // Break — no auth, no point continuing
            break;
          }

          if (response.statusCode >= 200 && response.statusCode < 300) {
            // Happy path: mark customer picked server-side, then clean up
            try {
              await ApiService.markCustomerPicked(routeId, customerId);
            } catch (_) {
              // Non-fatal: route progress update failed, but pickup was recorded
            }
            await _database.deletePickup(id);
            await PhotoStore.deletePhoto(beforePath);
            await PhotoStore.deletePhoto(afterPath);
          } else {
            // Non-200 (4xx/5xx): bump attempts, transition to failed if maxed
            final newAttempts = attempts + 1;
            final newStatus = newAttempts >= _maxRetries ? 'failed' : 'pending';
            await _database.updatePickupStatus(
              id,
              status: newStatus,
              attempts: newAttempts,
              lastError:
                  'Receiver rejected pickup (HTTP ${response.statusCode})',
            );
          }
        } catch (e) {
          // Network error or file-not-found: check connectivity
          final conn = await _connectivity();
          if (conn.contains(ConnectivityResult.none)) {
            // Offline mid-flush — stop without incrementing
            break;
          }
          // Real error — bump attempts
          final newAttempts = attempts + 1;
          final newStatus = newAttempts >= _maxRetries ? 'failed' : 'pending';
          await _database.updatePickupStatus(
            id,
            status: newStatus,
            attempts: newAttempts,
            lastError: 'Pickup delivery failed; retained unchanged for retry',
          );
        }
      }
    } finally {
      _flushing = false;
      await refreshCounts();
    }
  }

  // ── resetForRetry ────────────────────────────────────────────────────────────

  /// Reset a failed item for retry.
  ///
  /// C5 fix: resets BOTH status='pending' AND attempts=0 AND clears last_error.
  /// Resetting status alone (the C5 gap in the web app) is insufficient.
  /// After reset, triggers flush immediately.
  Future<void> resetForRetry(int id) async {
    if (await _database.quarantineReason(id) != null) return;
    await _database.updatePickupStatus(
      id,
      status: 'pending',
      attempts: 0,
      lastError: null,
    );
    await refreshCounts();
    await flush();
  }

  // ── discard ──────────────────────────────────────────────────────────────────

  /// Discard a queued item (pending or failed).
  /// Deletes the row and its photo files.
  /// [reason] is logged to console (discard_log table deferred to v2).
  Future<void> discard(int id,
      {required String beforePath,
      required String afterPath,
      String reason = ''}) async {
    debugPrint('[PickupQueue] Discard id=$id reason="$reason"');
    await _database.deletePickup(id);
    await PhotoStore.deletePhoto(beforePath);
    await PhotoStore.deletePhoto(afterPath);
    await refreshCounts();
  }
}
