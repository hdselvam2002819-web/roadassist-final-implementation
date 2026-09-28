import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/app_theme.dart';
import 'screens/shared/startup_screen.dart';
import 'services/api_client.dart';
import 'services/token_storage_service.dart';
import 'state/backend_connection_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  const tokenStorage = TokenStorageService();
  final apiClient = ApiClient(tokenStorage);

  runApp(
    ChangeNotifierProvider(
      create: (_) => BackendConnectionController(apiClient),
      child: const RoadAssistApp(
        tokenStorage: tokenStorage,
      ),
    ),
  );
}

class RoadAssistApp extends StatelessWidget {
  const RoadAssistApp({
    required this.tokenStorage,
    super.key,
  });

  final TokenStorageService tokenStorage;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RoadAssist',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      home: StartupScreen(
        tokenStorage: tokenStorage,
      ),
    );
  }
}