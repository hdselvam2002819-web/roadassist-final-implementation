import 'package:flutter/material.dart';

/// Read-only role indicator for authenticated RoadAssist navigation shells.
/// Role comes from the already-validated shell, never from an editable label.
/// Exclude on Profile and all authentication/account-editing routes.
class RoleHeaderChip extends StatelessWidget {
  const RoleHeaderChip.driver({super.key}) : isDriver = true;
  const RoleHeaderChip.garage({super.key}) : isDriver = false;

  final bool isDriver;

  @override
  Widget build(BuildContext context) {
    final label = isDriver ? 'Driver' : 'Garage';
    return Padding(
      padding: const EdgeInsets.only(right: 16),
      child: Semantics(
        label: '$label account',
        child: ExcludeSemantics(
          child: Container(
            key: Key(
              isDriver ? 'role_header_chip_driver' : 'role_header_chip_garage',
            ),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0xFFF1FAFC),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: const Color(0xFF9CC7D0)),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x300B5D6B),
                  blurRadius: 9,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  isDriver
                      ? Icons.directions_car_outlined
                      : Icons.storefront_outlined,
                  size: 16,
                  color: const Color(0xFF0B5D6B),
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: const Color(0xFF0B5D6B),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
