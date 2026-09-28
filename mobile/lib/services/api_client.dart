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
          final accessToken =
              await _tokenStorage.readAccessToken();

          if (
            accessToken != null &&
            accessToken.trim().isNotEmpty
          ) {
            options.headers['Authorization'] =
                'Bearer $accessToken';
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
      () => _dio.get(
        path,
        queryParameters: queryParameters,
      ),
    );
  }

  Future<Response<dynamic>> post(
    String path, {
    Object? data,
  }) {
    return _performRequest(
      () => _dio.post(path, data: data),
    );
  }

  Future<Response<dynamic>> patch(
    String path, {
    Object? data,
  }) {
    return _performRequest(
      () => _dio.patch(path, data: data),
    );
  }

  Future<Response<dynamic>> delete(
    String path, {
    Object? data,
  }) {
    return _performRequest(
      () => _dio.delete(path, data: data),
    );
  }

  Future<String> testHealthConnection() async {
    final response = await get(ApiConfig.healthEndpoint);
    final responseData = response.data;

    if (
      responseData is Map &&
      responseData['status'] == 'ok'
    ) {
      final backendMessage = responseData['message'];

      if (backendMessage is String) {
        return backendMessage;
      }

      return 'Connected to RoadAssist backend.';
    }

    throw const ApiException(
      'The backend returned an unexpected response.',
    );
  }

  Future<Response<dynamic>> _performRequest(
    Future<Response<dynamic>> Function() request,
  ) async {
    try {
      return await request();
    } on DioException catch (error) {
      throw _mapDioException(error);
    }
  }

  ApiException _mapDioException(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return const ApiException(
            'The request timed out. Please try again.',
        );

      case DioExceptionType.connectionError:
        return const ApiException(
          'Unable to connect. Please try again.',
        );

      case DioExceptionType.badResponse:
        return _mapStatusCode(
          error.response?.statusCode,
          error.response?.data,
        );

      case DioExceptionType.cancel:
        return const ApiException(
          'The request was cancelled.',
        );

      case DioExceptionType.badCertificate:
        return const ApiException(
          'A secure connection could not be established.',
        );

      case DioExceptionType.unknown:
        return const ApiException(
          'Unable to connect. Please try again.',
        );
    }
  }

  ApiException _mapStatusCode(
    int? statusCode,
    dynamic responseData,
  ) {
    switch (statusCode) {
      case 400:
        return ApiException(
          _safeBackendDetail(responseData) ??
              'Please check the information and try again.',
        );

      case 401:
        return const ApiException(
          'Your session has expired. Please sign in again.',
        );

      case 403:
        return const ApiException(
          'You do not have permission to perform this action.',
        );

      case 404:
        return const ApiException(
          'The requested information was not found.',
        );

      case 409:
        return ApiException(
          _safeBackendDetail(responseData) ??
              'This action conflicts with the current status.',
        );

      default:
        if (statusCode != null && statusCode >= 500) {
          return const ApiException(
            'The server is temporarily unavailable. '
            'Please try again.',
          );
        }

        return const ApiException(
          'The request could not be completed.',
        );
    }
  }

  String? _safeBackendDetail(dynamic responseData) {
    if (responseData is! Map) {
      return null;
    }

    final detail = responseData['detail'];

    if (detail is String && detail.trim().isNotEmpty) {
      return detail;
    }

    return null;
  }
}