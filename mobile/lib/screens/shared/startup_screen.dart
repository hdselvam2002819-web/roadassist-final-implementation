import 'package:flutter/material.dart';

class StartupScreen extends StatelessWidget {
  const StartupScreen({
    required this.message,
    this.isChecking = false,
    this.onRetry,
    this.onUseLogin,
    this.retryLabel = 'Retry Session Check',
    super.key,
  });

  final String message;
  final bool isChecking;
  final VoidCallback? onRetry;
  final VoidCallback? onUseLogin;
  final String retryLabel;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(Icons.car_repair, size: 72),
                  const SizedBox(height: 20),
                  Text(
                    'RoadAssist',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 24),

                  if (isChecking) ...[
                    const Center(
                      child: CircularProgressIndicator(
                        key: Key('session_startup_loading'),
                      ),
                    ),
                    const SizedBox(height: 20),
                  ],

                  Text(
                    message,
                    key: const Key('session_startup_message'),
                    textAlign: TextAlign.center,
                  ),

                  if (!isChecking && onRetry != null) ...[
                    const SizedBox(height: 24),
                    FilledButton(
                      key: const Key('session_startup_retry'),
                      onPressed: onRetry,
                      child: Text(retryLabel),
                    ),
                  ],

                  if (!isChecking && onUseLogin != null) ...[
                    const SizedBox(height: 12),
                    OutlinedButton(
                      key: const Key('session_startup_login'),
                      onPressed: onUseLogin,
                      child: const Text('Use Login Instead'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
