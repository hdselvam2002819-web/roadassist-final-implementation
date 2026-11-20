import 'package:flutter/material.dart';

/// Displays the server-supplied place label or exact saved pin coordinates.
/// Never geocodes, guesses or alters the stored breakdown position.
class BreakdownLocationPanel extends StatelessWidget {
  const BreakdownLocationPanel({
    required this.location,
    this.title = 'Breakdown location',
    this.locationKey,
    super.key,
  });

  final String location;
  final String title;
  final Key? locationKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        // The page is already light blue. This stronger blue surface and
        // outlined edge make the confirmed breakdown location easy to find.
        color: const Color(0xFFC4E1FA),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF74A9D2), width: 1.3),
        boxShadow: const [
          BoxShadow(
            color: Color(0x160B5D6B),
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.location_on_outlined, color: colors.primary, size: 24),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  location.trim().isEmpty ? 'Location unavailable' : location,
                  key: locationKey,
                  softWrap: true,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
