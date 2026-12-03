import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_service.dart';

/// Thrown when a lot cannot be resolved from the local cache.
/// C3: This is an authorisation problem, not a degradation — do NOT fall
/// back to any admin-dashboard call on cache miss.
class NoAccessibleLotException implements Exception {
  final String message;
  const NoAccessibleLotException(this.message);
  @override
  String toString() => message;
}

/// Local lot cache for supervisor sessions.
///
/// Implements [WidgetsBindingObserver] so it can react to
/// [AppLifecycleState.resumed] and refresh stale data.
///
/// C2 (30-min freshness gate): Webhook URLs change rarely — they are admin
/// configuration, not per-pickup data. Refreshing on every foreground event
/// would add latency for no practical benefit. Cache staleness is bounded to
/// 30 minutes; a full re-login always resets the cache. This mirrors the
/// identical rationale documented in WorkerMobile.tsx (Tranche 0 follow-up 4).
///
/// [forceRefresh] zeroes [_cachedAt] and then calls [_maybeRefresh] immediately.
/// Because [_cachedAt] is 0, the 30-min gate inside [_maybeRefresh] always
/// passes, so a network refresh fires on every call. When [SyncCoordinator]
/// calls [forceRefresh] on every [AppLifecycleState.resumed] event, the gate
/// is effectively bypassed — refreshes fire every resume. This is intentional:
/// webhook URLs change rarely and the payload is small, so the cost is low.
/// If a true gated path is needed later, add a separate `maybeRefresh()` that
/// does NOT zero [_cachedAt] and have [SyncCoordinator] call that instead.
class LotCache with WidgetsBindingObserver {
  static const _lotsKey = 'assignedLots';
  static const _cachedAtKey = 'lotCachedAt';
  static const _refreshThresholdMs = 30 * 60 * 1000; // 30 minutes

  static const _secureStorage = FlutterSecureStorage();

  List<Map<String, dynamic>> _lots = [];
  int _cachedAt = 0;

  List<Map<String, dynamic>> get lots => List.unmodifiable(_lots);

  // ─── Lifecycle ───────────────────────────────────────────────────────────────

  /// Register this observer with [WidgetsBinding].
  /// Call once from the app shell (e.g. main.dart or the root widget).
  void register() {
    WidgetsBinding.instance.addObserver(this);
  }

  /// Unregister — call from the root widget's dispose().
  void unregister() {
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _maybeRefresh();
    }
  }

  // ─── Initialisation ──────────────────────────────────────────────────────────

  /// Populate the cache from the [assignedLots] field of the supervisorLogin
  /// response. Called immediately after a successful supervisor login.
  Future<void> seedFromLogin(List<dynamic> rawLots) async {
    _lots = rawLots.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    _cachedAt = DateTime.now().millisecondsSinceEpoch;
    await _persist();
  }

  /// Load the cache from SharedPreferences on app start (e.g. after a cold
  /// launch where the supervisor was already logged in).
  Future<void> loadFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_lotsKey);
    _cachedAt = prefs.getInt(_cachedAtKey) ?? 0;
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw) as List<dynamic>;
        _lots =
            decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {
        _lots = [];
      }
    }
  }

  // ─── Refresh ─────────────────────────────────────────────────────────────────

  /// Conditionally refresh the cache if it is older than 30 minutes.
  Future<void> _maybeRefresh() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _cachedAt < _refreshThresholdMs) return;

    final token = await ApiService.readSupervisorTokenSafely();
    if (token == null || token.isEmpty) return; // not a supervisor session

    try {
      final freshLots = await ApiService.getAssignedLots(token);
      _lots =
          freshLots.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      _cachedAt = DateTime.now().millisecondsSinceEpoch;
      await _persist();
    } catch (_) {
      // Refresh failure is non-fatal — keep the stale cache.
    }
  }

  /// Zeroes [_cachedAt] and triggers an immediate network refresh.
  ///
  /// Note: each call re-zeroes [_cachedAt] before the 30-min gate inside
  /// [_maybeRefresh] is checked, so the gate is always bypassed here.
  /// When called from [SyncCoordinator] on every resume, refreshes fire
  /// every resume — acceptable because webhook URLs change rarely.
  Future<void> forceRefresh() async {
    _cachedAt = 0;
    await _maybeRefresh();
  }

  // ─── Lot resolution ──────────────────────────────────────────────────────────

  /// Pickup pricing must never use a suffix-only ownership guess.
  Map<String, dynamic> resolveCanonicalCode(String code) {
    final matches = _lots.where((lot) => lot['lotCode'] == code).toList();
    if (!RegExp(r'^[A-Z][A-Z0-9]*-[0-9]{3,}$').hasMatch(code) ||
        matches.length != 1) {
      throw const NoAccessibleLotException(
          'Exact, unique canonical lot required. Refresh Lots or contact your administrator.');
    }
    return Map<String, dynamic>.from(matches.single);
  }

  /// Resolve the lot for a customer at submit time.
  ///
  /// Algorithm (§3):
  ///   1. Parse the trailing digits from [mafCode] (e.g. "MAF-042" → 42).
  ///   2. Match against cached lots by lotNumber (int comparison).
  ///   3. Fallback: match by lotCode string, stripping leading zeros on both
  ///      sides before comparing (fixes the case where lotNumber was null due
  ///      to a silent admin-dashboard enrichment failure at login time).
  ///   4. On miss, throw [NoAccessibleLotException] — no fallback.
  ///
  /// Returns the full lot map so the caller can read paytWebhook /
  /// monthlyWebhook / lotCode / lotName / lotId / lotNumber.
  Map<String, dynamic> resolveByMafCode(String mafCode) {
    // Extract trailing digits from the MAF code
    final digits = RegExp(r'\d+$').firstMatch(mafCode)?.group(0);
    if (digits == null || digits.isEmpty) {
      throw NoAccessibleLotException(
          'Cannot resolve lot: MAF code "$mafCode" contains no trailing digits.');
    }
    final lotNum = int.tryParse(digits);
    if (lotNum == null) {
      throw NoAccessibleLotException(
          'Cannot resolve lot: trailing digits "$digits" in "$mafCode" are not a valid integer.');
    }

    for (final lot in _lots) {
      // Primary: match by lotNumber (integer field from admin dashboard)
      final cachedLotNumber = lot['lotNumber'];
      if (cachedLotNumber != null) {
        final cached = int.tryParse(cachedLotNumber.toString());
        if (cached == lotNum) return lot;
      }
      // Fallback 1: direct lotCode == mafCode string match.
      // Handles prefixed codes like "MOT-027" == "MOT-027".
      final lotCode = lot['lotCode']?.toString() ?? '';
      if (lotCode.isNotEmpty && lotCode == mafCode) return lot;

      // Fallback 2: strip leading zeros from numeric-only lot codes
      // (e.g. cached "027" → 27 == lotNum 27).
      if (lotCode.isNotEmpty) {
        final strippedLotCode = lotCode.replaceAll(RegExp(r'^0+'), '');
        final parsedLotCode = int.tryParse(strippedLotCode);
        if (parsedLotCode != null && parsedLotCode == lotNum) return lot;
      }

      // Fallback 3: extract numeric suffix from prefixed lot codes
      // (e.g. "MOT-027" → suffix "027" → 27 == lotNum 27).
      if (lotCode.isNotEmpty) {
        final lotCodeDigits = RegExp(r'\d+$').firstMatch(lotCode)?.group(0);
        if (lotCodeDigits != null) {
          final parsedSuffix = int.tryParse(lotCodeDigits);
          if (parsedSuffix != null && parsedSuffix == lotNum) return lot;
        }
      }
    }

    throw NoAccessibleLotException(
        'Lot not found in cache for MAF code "$mafCode" (lotNumber=$lotNum). '
        'If you are assigned to this lot, tap "Refresh Lots" to reload your '
        'lot assignments, then try again.');
  }

  // ─── Persistence ─────────────────────────────────────────────────────────────

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lotsKey, jsonEncode(_lots));
    await prefs.setInt(_cachedAtKey, _cachedAt);
  }
}

/// Singleton accessor — register once in main(), use anywhere.
final lotCache = LotCache();
