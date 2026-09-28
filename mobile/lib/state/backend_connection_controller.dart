import 'package:flutter/foundation.dart';

import '../services/api_client.dart';
import '../services/api_exception.dart';

class BackendConnectionController extends ChangeNotifier {
  BackendConnectionController(this._apiClient);

  final ApiClient _apiClient;

  bool _isLoading = false;
  bool? _isConnected;
  String _message =
      'Test whether the app can reach the RoadAssist backend.';

  bool get isLoading => _isLoading;
  bool? get isConnected => _isConnected;
  String get message => _message;

  Future<void> testConnection() async {
    if (_isLoading) {
      return;
    }

    _isLoading = true;
    _message = 'Connecting to RoadAssist...';
    notifyListeners();

    try {
      final backendMessage =
          await _apiClient.testHealthConnection();

      _isConnected = true;
      _message = backendMessage;
    } on ApiException catch (error) {
      _isConnected = false;
      _message = error.userMessage;
    } catch (_) {
      _isConnected = false;
      _message = 'Unable to connect. Please try again.';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }
}