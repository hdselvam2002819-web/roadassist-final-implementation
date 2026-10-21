import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';

import '../config/api_config.dart';
import 'api_exception.dart';
import 'token_storage_service.dart';

class ApiClient {
  ApiClient(this._tokenStorage)
    : _dio = Dio(
        BaseOptions(
          baseUrl: ApiConfig.baseUrl,
          connectTimeout: ApiConfig.connectTimeout,
          receiveTimeout: ApiConfig.receiveTimeout,
          sendTimeout: ApiConfig.sendTimeout,
          headers: const {
            'Accept': 'application/json',
            'Content-Type': 'application/json',
          },
        ),
      ) {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final requestPath = options.uri.path;

          if (ApiConfig.isPublicEndpoint(requestPath)) {
            options.headers.remove('Authorization');
            handler.next(options);
            return;
          }

          final accessToken = await _tokenStorage.readAccessToken();

          if (accessToken != null && accessToken.trim().isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $accessToken';
          }

          handler.next(options);
        },
      ),
    );
  }

  final TokenStorageService _tokenStorage;
  final Dio _dio;

  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    return _performRequest(
      () => _dio.get(path, queryParameters: queryParameters),
    );
  }

  Future<Response<dynamic>> post(String path, {Object? data}) {
    return _performRequest(() => _dio.post(path, data: data));
  }

  Future<Response<dynamic>> patch(String path, {Object? data}) {
    return _performRequest(() => _dio.patch(path, data: data));
  }

  Future<Response<dynamic>> delete(String path, {Object? data}) {
    return _performRequest(() => _dio.delete(path, data: data));
  }

  Future<String> testHealthConnection() async {
    final response = await get(ApiConfig.healthEndpoint);
    final responseData = response.data;

    if (responseData is Map && responseData['status'] == 'ok') {
      final backendMessage = responseData['message'];

      if (backendMessage is String) {
        return backendMessage;
      }

      return 'Connected to RoadAssist backend.';
    }

    throw const ApiException('The backend returned an unexpected response.');
  }

  Future<Response<dynamic>> _performRequest(
    Future<Response<dynamic>> Function() request,
  ) async {
    try {
      return await request();
    } on DioException catch (error) {
      debugPrint(
        'API diagnostic: '
        'type=${error.type}, '
        'status=${error.response?.statusCode}',
      );

      throw _mapDioException(error);
    }
  }

  ApiException _mapDioException(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return const ApiException('The request timed out. Please try again.');

      case DioExceptionType.connectionError:
        return const ApiException('Unable to connect. Please try again.');

      case DioExceptionType.badResponse:
        return _mapStatusCode(error.response?.statusCode, error.response?.data);

      case DioExceptionType.cancel:
        return const ApiException('The request was cancelled.');

      case DioExceptionType.badCertificate:
        return const ApiException(
          'A secure connection could not be established.',
        );

      case DioExceptionType.unknown:
        return const ApiException('Unable to connect. Please try again.');
    }
  }

  ApiException _mapStatusCode(int? statusCode, dynamic responseData) {
    final fieldErrors = _extractFieldErrors(responseData);
    final backendMessage = _safeBackendMessage(responseData);

    switch (statusCode) {
      case 400:
        return ApiException(
          backendMessage ??
              _firstFieldError(fieldErrors) ??
              'Please check the information and try again.',
          fieldErrors: fieldErrors,
          statusCode: statusCode,
        );

      case 401:
        final authenticationMessage =
            backendMessage ?? _firstFieldError(fieldErrors);

        if (authenticationMessage != null &&
            !authenticationMessage.toLowerCase().contains('token')) {
          return ApiException(
            authenticationMessage,
            fieldErrors: fieldErrors,
            statusCode: statusCode,
          );
        }

        return ApiException(
          'Your session has expired. Please sign in again.',
          statusCode: statusCode,
        );

      case 403:
        return ApiException(
          'You do not have permission to perform this action.',
          statusCode: statusCode,
        );

      case 404:
        return ApiException(
          'The requested information was not found.',
          statusCode: statusCode,
        );

      case 409:
        return ApiException(
          backendMessage ??
              _firstFieldError(fieldErrors) ??
              'This action conflicts with the current status.',
          fieldErrors: fieldErrors,
          statusCode: statusCode,
        );

      default:
        if (statusCode == 503 && backendMessage != null) {
          return ApiException(
            backendMessage,
            fieldErrors: fieldErrors,
            statusCode: statusCode,
          );
        }

        if (statusCode != null && statusCode >= 500) {
          return ApiException(
            'The server is temporarily unavailable. '
            'Please try again.',
            statusCode: statusCode,
          );
        }

        return ApiException(
          'The request could not be completed.',
          statusCode: statusCode,
        );
    }
  }

  String? _safeBackendMessage(dynamic responseData) {
    if (responseData is! Map) {
      return null;
    }

    final detail = responseData['detail'];

    if (detail is String && detail.trim().isNotEmpty) {
      return detail;
    }

    final message = responseData['message'];

    if (message is String && message.trim().isNotEmpty) {
      return message;
    }

    return null;
  }

  Map<String, List<String>> _extractFieldErrors(dynamic responseData) {
    if (responseData is! Map) {
      return const {};
    }

    final fieldErrors = <String, List<String>>{};

    for (final entry in responseData.entries) {
      final fieldName = entry.key.toString();

      if (fieldName == 'detail' || fieldName == 'message') {
        continue;
      }

      final value = entry.value;

      if (value is String && value.trim().isNotEmpty) {
        fieldErrors[fieldName] = [value];
      } else if (value is List) {
        final messages = value
            .whereType<String>()
            .where((message) => message.trim().isNotEmpty)
            .toList();

        if (messages.isNotEmpty) {
          fieldErrors[fieldName] = messages;
        }
      }
    }

    return fieldErrors;
  }

  String? _firstFieldError(Map<String, List<String>> fieldErrors) {
    for (final errors in fieldErrors.values) {
      if (errors.isNotEmpty) {
        return errors.first;
      }
    }

    return null;
  }
}
