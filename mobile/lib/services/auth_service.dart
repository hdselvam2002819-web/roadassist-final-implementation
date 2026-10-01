import '../config/api_config.dart';
import '../models/user_model.dart';
import 'api_client.dart';
import 'api_exception.dart';
import 'token_storage_service.dart';

class AuthService {
  AuthService(this._apiClient, this._tokenStorage);

  final ApiClient _apiClient;
  final TokenStorageService _tokenStorage;

  Future<UserModel> login({
    required String email,
    required String password,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.loginEndpoint,
      data: {'email': email.trim(), 'password': password},
    );

    final data = _responseMap(response.data);

    final accessToken = data['access'];
    final refreshToken = data['refresh'];
    final userData = data['user'];

    if (accessToken is! String ||
        accessToken.isEmpty ||
        refreshToken is! String ||
        refreshToken.isEmpty ||
        userData is! Map) {
      throw const ApiException(
        'The login response was incomplete. Please try again.',
      );
    }

    await _tokenStorage.saveTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
    );

    return UserModel.fromJson(Map<String, dynamic>.from(userData));
  }

  Future<UserModel> register({
    required String username,
    required String email,
    required String phoneNumber,
    required String role,
    required String password,
    required String passwordConfirm,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.registerEndpoint,
      data: {
        'username': username.trim(),
        'email': email.trim(),
        'phone_number': phoneNumber.trim(),
        'role': role,
        'password': password,
        'password_confirm': passwordConfirm,
      },
    );

    final data = _responseMap(response.data);
    final userData = data['user'];

    if (userData is! Map) {
      throw const ApiException(
        'The registration response was incomplete. Please try again.',
      );
    }

    return UserModel.fromJson(Map<String, dynamic>.from(userData));
  }

  Future<UserModel> getCurrentUser() async {
    final response = await _apiClient.get(ApiConfig.meEndpoint);

    final data = _responseMap(response.data);

    return UserModel.fromJson(data);
  }

  Future<String> verifyEmail({
    required String uid,
    required String token,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.verifyEmailEndpoint,
      data: {'uid': uid.trim(), 'token': token.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<String> resendVerification({required String email}) async {
    final response = await _apiClient.post(
      ApiConfig.resendVerificationEndpoint,
      data: {'email': email.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<String> requestPasswordReset({required String email}) async {
    final response = await _apiClient.post(
      ApiConfig.passwordResetRequestEndpoint,
      data: {'email': email.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<String> confirmPasswordReset({
    required String uid,
    required String token,
    required String newPassword,
    required String newPasswordConfirm,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.passwordResetConfirmEndpoint,
      data: {
        'uid': uid.trim(),
        'token': token.trim(),
        'new_password': newPassword,
        'new_password_confirm': newPasswordConfirm,
      },
    );

    await _tokenStorage.clearTokens();

    return _messageFromResponse(response.data);
  }

  Map<String, dynamic> _responseMap(dynamic data) {
    if (data is! Map) {
      throw const ApiException('The server returned an unexpected response.');
    }

    return Map<String, dynamic>.from(data);
  }

  String _messageFromResponse(dynamic data) {
    final responseData = _responseMap(data);
    final message = responseData['message'];

    if (message is String && message.trim().isNotEmpty) {
      return message;
    }

    throw const ApiException('The server returned an unexpected response.');
  }
}
