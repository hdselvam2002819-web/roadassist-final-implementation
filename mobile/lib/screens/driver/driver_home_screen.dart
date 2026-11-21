import 'package:flutter/material.dart';

/// Authenticated Driver introduction. The parent shell provides the primary
/// breakdown action and the navigation shortcuts directly beneath this header.
class DriverHomeScreen extends StatelessWidget {
  const DriverHomeScreen({required this.username, super.key});

  final String username;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return ConstrainedBox(
      key: const Key('driver_home_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Align the introduction slightly lower within the Driver Home tab.
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(15),
                  child: ExcludeSemantics(
                    child: Icon(
                      Icons.directions_car_outlined,
                      size: 36,
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        'Driver Home',
                        key: const Key('driver_home_heading'),
                        style: theme.textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      'Welcome, $username',
                      key: const Key('driver_home_welcome'),
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: colors.onSurface,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // An account descriptor, not a tappable action or a filled button.
          // This is a label, not a button. Let enlarged text wrap on
          // narrow phones rather than letting the horizontal Row overflow.
          Row(
            children: [
              Icon(Icons.person_outline, size: 18, color: colors.primary),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  'Driver Account',
                  key: const Key('driver_home_account_type'),
                  softWrap: true,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: colors.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          // Match the breathing room between the approval badge and
          // garage status card on Garage Home.
          const SizedBox(height: 36),
          Text(
            'Need roadside help? Start here.',
            key: const Key('driver_home_upcoming_message'),
            style: theme.textTheme.bodyLarge,
          ),
        ],
      ),
    );
  }
}
