import 'package:flutter/material.dart';

/// Short preview text only. Full source guidance remains available below.
List<String> requestGuidancePreview(String original, {int maxPoints = 2}) {
  if (maxPoints <= 0) return const [];
  final normalized = original.trim().replaceAll(RegExp(r'\r\n?'), '\n');
  if (normalized.isEmpty) return const [];
  final separated = normalized.replaceAllMapped(
    RegExp(r'([.!?;])\s+'),
    (match) => '${match.group(1)}\n',
  );
  return separated
      .split(RegExp(r'\n+'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .take(maxPoints)
      .toList(growable: false);
}

/// Shows a small, readable preview, without discarding or rewriting the
/// backend's authoritative safety advice or preliminary guidance.
class RequestGuidance extends StatelessWidget {
  const RequestGuidance({
    required this.title,
    required this.fullText,
    required this.expansionKey,
    this.safety = false,
    this.important = false,
    super.key,
  });

  final String title;
  final String fullText;
  final Key expansionKey;
  final bool safety;
  final bool important;

  @override
  Widget build(BuildContext context) {
    final message = fullText.trim();
    if (message.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    // Keep every original sentence available without repeating the preview
    // as a dense expanded paragraph.
    final allPoints = requestGuidancePreview(message, maxPoints: 9999);
    // Safety-critical guidance is never hidden behind an expansion control.
    // Non-safety explanatory guidance remains compact and expandable.
    final points = safety
        ? allPoints
        : allPoints.take(2).toList(growable: false);
    final remainingPoints = safety
        ? const <String>[]
        : allPoints.skip(2).toList(growable: false);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (safety) ...[
                Icon(
                  Icons.warning_amber_outlined,
                  size: 18,
                  color: theme.colorScheme.error,
                ),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final point in points)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('•  '),
                  Expanded(child: Text(point)),
                ],
              ),
            ),
          if (safety && important) ...[
            const SizedBox(height: 4),
            Text(
              'Check all safety risks before accepting or starting work.',
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: theme.colorScheme.error,
              ),
            ),
          ],
          if (remainingPoints.isNotEmpty)
            ExpansionTile(
              key: expansionKey,
              initiallyExpanded: false,
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              title: Text('More guidance'),
              children: [
                for (final point in remainingPoints)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('•  '),
                        Expanded(child: SelectableText(point)),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
