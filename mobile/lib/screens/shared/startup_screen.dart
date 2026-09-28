import 'package:flutter/material.dart';

import '../../services/token_storage_service.dart';
import 'connection_test_screen.dart';

class StartupScreen extends StatefulWidget {
  const StartupScreen({
    required this.tokenStorage,
    super.key,
  });

  final TokenStorageService tokenStorage;

  @override
  State<StartupScreen> createState() => _StartupScreenState();
}

class _StartupScreenState extends State<StartupScreen> {
  @override
  void initState() {
    super.initState();
    _checkStoredSession();
  }

  Future<void> _checkStoredSession() async {
    await widget.tokenStorage.readAccessToken();

    if (!mounted) {
      return;
    }

    await Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => const ConnectionTestScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.car_repair,
                  size: 72,
                ),
                SizedBox(height: 20),
                Text(
                  'RoadAssist',
                  style: TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 24),
                CircularProgressIndicator(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}