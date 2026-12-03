import 'package:flutter/material.dart';
import '../services/pickup_contract.dart';

/// No default selection and no base-class rewrite. This is a price intent,
/// not permission to bill; the authenticated receiver remains authoritative.
class PickupPlanSelector extends StatelessWidget {
  const PickupPlanSelector(
      {super.key,
      required this.customerType,
      required this.binType,
      required this.wheelieType,
      required this.monthly,
      required this.value,
      required this.onChanged});

  final String customerType;
  final String binType;
  final String wheelieType;
  final bool monthly;
  final String? value;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    if (PickupContract.billingMode(customerType, monthly: monthly) != 'PAYT') {
      return const SizedBox.shrink();
    }
    final plans = PickupContract.availablePlans(
        customerType: customerType,
        binType: binType,
        wheelieType: wheelieType,
        monthly: monthly);
    final options = [...plans, PickupContract.existingService];
    final safeValue = options.contains(value) ? value : null;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        key: ValueKey('pickup-plan-${options.join('-')}'),
        value: safeValue,
        isExpanded: true,
        dropdownColor: const Color(0xFF202630),
        style: const TextStyle(color: Colors.white),
        decoration: const InputDecoration(labelText: 'PAYT pricing plan *'),
        hint: const Text('Choose a plan — no automatic upgrade',
            style: TextStyle(color: Colors.grey)),
        items: options
            .map((id) => DropdownMenuItem(
                value: id,
                child: Text(id == PickupContract.existingService
                    ? 'Existing service tier — hold for verification'
                    : PickupContract.plans[id]!)))
            .toList(),
        onChanged: onChanged,
        validator: (id) =>
            id == null ? 'Explicit pricing selection required' : null,
      ),
      const SizedBox(height: 6),
      const Text(
          'Customer class stays unchanged. Existing or other service tiers '
          'are retained locally for verification; never replaced by a higher plan.',
          style: TextStyle(color: Colors.grey, fontSize: 12)),
      if (plans.isEmpty)
        const Text(
            'Commercial PAYT plans require a confirmed 240L wheelie bin. '
            'Other bins keep their existing service tier on hold.',
            style: TextStyle(color: Colors.orange, fontSize: 12)),
    ]);
  }
}
