import 'dart:math';

/// Client hints only: the receiver must authenticate and resolve ownership,
/// billing mode, eligibility and amount independently before any side effect.
class PickupContract {
  static const version = 't64-pricing-v1';
  static const channel = 'field-scheduler-mobile';
  static const existingService = 'existing-service';
  static const plans = <String, String>{
    'res-2000': 'Residential — ₦2,000',
    'res-3000': 'Residential — ₦3,000',
    'com-240-6000': 'Commercial 240L — ₦6,000',
    'com-240-8000': 'Commercial 240L — ₦8,000',
  };

  static String billingMode(String customerType, {bool monthly = false}) {
    final type = customerType.toLowerCase();
    if (type.contains('fixed')) return 'FIXED';
    if (monthly || type.contains('monthly')) return 'MONTHLY';
    if (type.contains('payt') ||
        type.contains('residential') ||
        type.contains('commercial') ||
        type.contains('business')) return 'PAYT';
    return 'unknown';
  }

  static bool commercial(String customerType, String wheelieType) {
    final type = customerType.toLowerCase();
    // Class and mode are independent: PAYT - Business is not residential.
    if (type.contains('commercial') || type.contains('business')) return true;
    if (type.contains('residential')) return false;
    return wheelieType.toLowerCase() == 'commercial';
  }

  static List<String> availablePlans(
      {required String customerType,
      required String binType,
      required String wheelieType,
      bool monthly = false}) {
    if (billingMode(customerType, monthly: monthly) != 'PAYT') return [];
    if (commercial(customerType, wheelieType)) {
      return binType == 'Wheelie Bin 240L'
          ? ['com-240-6000', 'com-240-8000']
          : [];
    }
    return ['res-2000', 'res-3000'];
  }

  static bool canonicalLot(String lot) =>
      RegExp(r'^[A-Z][A-Z0-9]*-[0-9]{3,}$').hasMatch(lot);

  /// Generate once for a new queue row, never while migrating or retrying.
  static String newEventId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static Map<String, dynamic> forNewQueue(Map<String, dynamic> payload) {
    final fields = Map<String, dynamic>.from(payload);
    // Callers cannot recycle an identity from a previous pickup.
    fields['clientEventId'] = newEventId();
    fields['submittedFrom'] = 'FieldWorker';
    fields['channel'] = channel;
    return fields;
  }

  static String? quarantineReason(Map<String, dynamic> fields) {
    const rawAmounts = [
      'amount',
      'price',
      'quotedAmount',
      'unitPrice',
      'total'
    ];
    if (rawAmounts.any(fields.containsKey))
      return 'Client amount is not allowed';
    if (!RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
        .hasMatch(fields['clientEventId']?.toString() ?? '')) {
      return 'Legacy identity unverifiable — hold for reconciliation';
    }
    if (!canonicalLot(fields['lotCode']?.toString() ?? '')) {
      return 'Canonical lot required — hold for reconciliation';
    }
    if (fields['channel'] != channel) return 'Unknown pickup channel';
    final type = fields['customerType']?.toString() ?? '';
    final mode = fields['billingMode'];
    if (!['PAYT', 'MONTHLY', 'FIXED'].contains(mode) || type.isEmpty) {
      return 'Billing context unverifiable — hold for reconciliation';
    }
    final inferredMode = billingMode(type);
    if (inferredMode != 'unknown' && inferredMode != mode) {
      return 'Billing mode conflicts with customer record';
    }
    final plan = fields['pricingPlanId'];
    final planVersion = fields['pricingPlanVersion'];
    if (mode != 'PAYT') {
      return plan == null && planVersion == null
          ? null
          : 'PAYT plan on non-PAYT pickup';
    }
    if (plan == null || planVersion != version) {
      return 'Existing service or legacy price unverifiable — hold for reconciliation';
    }
    final available = availablePlans(
        customerType: type,
        binType: fields['binType']?.toString() ?? '',
        wheelieType: fields['wheelieBinType']?.toString() ?? '');
    if (!available.contains(plan))
      return 'Plan does not match customer type or confirmed bin';
    final quantity = int.tryParse(fields['binQuantity']?.toString() ?? '');
    if (quantity == null || quantity < 1)
      return 'Positive integral quantity required';
    return null;
  }

  /// No transformation on retry: never choose a plan, reprice or mint an ID.
  static Map<String, String> wireFields(Map<String, dynamic> payload) {
    final reason = quarantineReason(payload);
    if (reason != null) throw StateError(reason);
    return {
      for (final entry in payload.entries)
        if (entry.value != null &&
            entry.value.toString().trim().isNotEmpty &&
            entry.value.toString() != 'null' &&
            entry.value.toString() != 'undefined')
          entry.key: entry.value.toString().trim(),
    };
  }
}
