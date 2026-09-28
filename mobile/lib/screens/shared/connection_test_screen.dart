import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/backend_connection_controller.dart';

class ConnectionTestScreen extends StatelessWidget {
  const ConnectionTestScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final controller =
        context.watch<BackendConnectionController>();

    final Color resultColor;
    final IconData resultIcon;

    if (controller.isConnected == true) {
      resultColor = Colors.green.shade700;
      resultIcon = Icons.check_circle;
    } else if (controller.isConnected == false) {
      resultColor = Theme.of(context).colorScheme.error;
      resultIcon = Icons.error;
    } else {
      resultColor = Theme.of(context).colorScheme.primary;
      resultIcon = Icons.info;
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('RoadAssist'),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: 520,
              ),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.car_repair,
                        size: 68,
                        color: Theme.of(context)
                            .colorScheme
                            .primary,
                      ),
                      const SizedBox(height: 20),
                      Text(
                        'Backend Connection',
                        style: Theme.of(context)
                            .textTheme
                            .headlineSmall
                            ?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Check whether this Android app can '
                        'communicate with the RoadAssist API.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 28),
                      Icon(
                        resultIcon,
                        color: resultColor,
                        size: 36,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        controller.message,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: resultColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 28),
                      FilledButton.icon(
                        onPressed: controller.isLoading
                            ? null
                            : controller.testConnection,
                        icon: controller.isLoading
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child:
                                    CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.sync),
                        label: Text(
                          controller.isLoading
                              ? 'Connecting...'
                              : 'Test API Connection',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}