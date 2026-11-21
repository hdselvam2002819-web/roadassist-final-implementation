import 'package:flutter/material.dart';

/// Compact, high-contrast summary of the details a user should verify first.
/// Pure presentation: this widget does not alter request or matching data.
class RequestEssentialItem {
  const RequestEssentialItem({
    required this.label,
    required this.value,
    required this.icon,
    this.key,
  });

  final String label;
  final String value;
  final IconData icon;
  final Key? key;
}

class RequestEssentialsCard extends StatelessWidget {
  const RequestEssentialsCard({
    required this.items,
    this.title,
    super.key,
  });

  final List<RequestEssentialItem> items;
  final String? title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        // Neutral surface: keep the existing labels, icons and spacing
        // without the previous yellow highlight.
        color: Colors.white,
        border: Border.all(color: const Color(0xFFDCE4E8), width: 1.2),
        borderRadius: BorderRadius.circular(15),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null) ...[
            Text(
              title!,
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
          ],
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(items[i].icon, size: 19, color: const Color(0xFF875F24)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: '${items[i].label}: ',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                        TextSpan(
                          text: items[i].value.isEmpty
                              ? 'Not provided'
                              : items[i].value,
                          style: const TextStyle(fontWeight: FontWeight.w400),
                        ),
                      ],
                    ),
                    key: items[i].key,
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
