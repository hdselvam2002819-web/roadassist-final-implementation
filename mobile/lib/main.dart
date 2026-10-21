import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/app_theme.dart';
import 'screens/auth/login_screen.dart';
import 'services/api_client.dart';
import 'services/auth_service.dart';
import 'services/token_storage_service.dart';
import 'state/session_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  const tokenStorage = TokenStorageService();
  final apiClient = ApiClient(tokenStorage);
  final authService = AuthService(apiClient, tokenStorage);

  runApp(
    MultiProvider(
      providers: [
        Provider<AuthService>.value(
          value: authService,
        ),
        ChangeNotifierProvider<SessionController>(
          create: (_) => SessionController(authService),
        ),
      ],
      child: const RoadAssistApp(),
    ),
  );
}

class RoadAssistApp extends StatelessWidget {
  const RoadAssistApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RoadAssist',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      home: const SessionGate(),
    );
  }
}

class SessionGate extends StatelessWidget {
  const SessionGate({super.key});

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();

    if (!session.isAuthenticated) {
      return const LoginScreen();
    }

    final user = session.currentUser!;

    return Scaffold(
      appBar: AppBar(title: const Text('RoadAssist')),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.check_circle_outline,
                  size: 72,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 20),
                Text(
                  'Login successful',
                  style: Theme.of(context).textTheme.headlineSmall
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                Text('Welcome, ${user.username}', textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text('Role: ${user.role}', textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
