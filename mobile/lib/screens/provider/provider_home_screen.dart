import 'package:flutter/material.dart';

/// Presentation-only content for the authenticated Provider destination.
///
/// The parent SessionGate supplies the validated username, role selection,
/// Scaffold, AppBar, scrolling, outer padding, and secure Logout action.
class ProviderHomeScreen extends StatelessWidget {
  const ProviderHomeScreen({required this.username, super.key});

  final String username;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return ConstrainedBox(
      key: const Key('provider_home_content'),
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
                    Icons.home_repair_service_outlined,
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
              'Provider home',
              key: const Key('provider_home_heading'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Welcome, $username',
            key: const Key('provider_home_welcome'),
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
                  'Provider account',
                  key: const Key('provider_home_account_type'),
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
                  'Provider availability and assistance-request tools '
                  'will be introduced in later phases. They are not '
                  'available from this screen yet.',
                  key: const Key('provider_home_upcoming_message'),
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
