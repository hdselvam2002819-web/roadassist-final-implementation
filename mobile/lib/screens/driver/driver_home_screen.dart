import 'package:flutter/material.dart';

/// Presentation-only content for the authenticated Driver destination.
///
/// The parent SessionGate supplies the validated username, role selection,
/// Scaffold, AppBar, scrolling, outer padding, and secure Logout action.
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
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ExcludeSemantics(
                  child: Icon(
                    Icons.directions_car_outlined,
                    size: 40,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          Semantics(
            header: true,
            child: Text(
              'Driver Home',
              key: const Key('driver_home_heading'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Welcome, $username',
            key: const Key('driver_home_welcome'),
            style: theme.textTheme.titleLarge?.copyWith(
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 24),
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Driver Account',
                  key: const Key('driver_home_account_type'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colors.primary,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'This is your RoadAssist home.',
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 16),
                const Divider(height: 1),
                const SizedBox(height: 16),
                Text(
                  'Use My Vehicles to add and manage your vehicles. '
                  'Breakdown reporting and roadside assistance tools '
                  'will be introduced in later phases.',
                  key: const Key('driver_home_upcoming_message'),
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.onSurfaceVariant,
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
