import 'package:flutter/material.dart';

/// Shared visual severity indicator. The server remains authoritative.
class RequestUrgencyBadge extends StatelessWidget {
  const RequestUrgencyBadge({required this.value, super.key});

  final String? value;

  @override
  Widget build(BuildContext context) {
    final urgency = (value ?? '').trim();
    final normalized = urgency.toLowerCase();
    final (Color background, Color border, Color foreground, IconData icon) =
        switch (normalized) {
          'emergency' || 'high' => (
            const Color(0xFFFCE4E7),
            const Color(0xFFE3A1AC),
            const Color(0xFF92243C),
            Icons.warning_amber_rounded,
          ),
          'medium' => (
            const Color(0xFFFFEFD0),
            const Color(0xFFE2BD73),
            const Color(0xFF775014),
            Icons.schedule_outlined,
          ),
          'low' => (
            const Color(0xFFE1F5E9),
            const Color(0xFF97CBAA),
            const Color(0xFF24643F),
            Icons.info_outline,
          ),
          _ => (
            const Color(0xFFE4F1FC),
            const Color(0xFF9BC3DB),
            const Color(0xFF255D80),
            Icons.info_outline,
          ),
        };
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Urgency', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 5),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: background,
                border: Border.all(color: border),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                child: Wrap(
                  spacing: 7,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Icon(icon, color: foreground, size: 18),
                    Text(
                      urgency.isEmpty ? 'Not recorded' : urgency,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: foreground,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
