import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';

import '../config/api_config.dart';
import 'api_exception.dart';
import 'session_token_coordinator.dart';
import 'token_storage_service.dart';

typedef RuntimeSessionRenewal = Future<void> Function({required int version});

class _SessionRequestContext {
  _SessionRequestContext({
    required this.version,
    required this.canUseSession,
    this.isStaged = false,
    this.stagedAccessToken,
    this.isRetry = false,
  });

  final int version;
  final bool canUseSession;
  final bool isStaged;
  final bool isRetry;

  String? stagedAccessToken;
  bool guardsLifecycle = false;
  bool isProtected = false;

  SessionCredentialSnapshot? sentSnapshot;
}

class _CapturedLogoutContext {
  _CapturedLogoutContext(LogoutCredentialSnapshot credentials)
    : _credentials = credentials;

  LogoutCredentialSnapshot? _credentials;

  LogoutCredentialSnapshot consume() {
    final credentials = _credentials;
    _credentials = null;

    if (credentials == null) {
      throw const ApiException(
        'The captured logout request has already been dispatched.',
      );
    }

    return credentials;
  }

  @override
  String toString() => '_CapturedLogoutContext(<redacted>)';
}

class ApiClient {
  ApiClient(TokenStorageService tokenStorage, {Dio? dio})
    : sessionTokens = SessionTokenCoordinator(tokenStorage),
      _dio =
          dio ??
          Dio(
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
          try {
            _removeAuthorization(options.headers);

            if (!_isBackendOrigin(options.uri)) {
              throw const ApiException(
                'This API client cannot send requests to another origin.',
              );
            }

            // Prevent the transport from forwarding credentials
            // through an automatically followed redirect.
            options.followRedirects = false;

            final suppliedContext = options.extra[_contextKey];

            if (suppliedContext is _CapturedLogoutContext) {
              _checkCancellation(options);
              _prepareCapturedLogout(options, suppliedContext);

              handler.next(options);
              return;
            }

            final context = suppliedContext is _SessionRequestContext
                ? suppliedContext
                : _newContext();

            options.extra[_contextKey] = context;

            _checkCancellation(options);

            final stagedAccessToken = context.stagedAccessToken;
            context.stagedAccessToken = null;

            if (ApiConfig.isPublicEndpoint(options.uri.path)) {
              // Public auth requests must not wait for renewal:
              // refresh itself uses this branch.
              handler.next(options);
              return;
            }

            context.guardsLifecycle = true;
            sessionTokens.requireCurrent(context.version);

            if (context.isStaged) {
              // Staged identity validation must never wait for
              // the renewal operation that invoked it.
              if (options.method.toUpperCase() != 'GET' ||
                  options.uri.path != ApiConfig.meEndpoint ||
                  stagedAccessToken == null ||
                  stagedAccessToken.trim().isEmpty) {
                throw const ApiException(
                  'An invalid identity-validation request was rejected.',
                );
              }

              options.headers['Authorization'] = 'Bearer $stagedAccessToken';

              handler.next(options);
              return;
            }

            context.isProtected = true;

            var waitedForRenewal = false;

            // The final credential read and handler.next() below
            // have no await between them.
            while (_renewalFuture != null) {
              waitedForRenewal = true;
              sessionTokens.requireCurrent(context.version);

              await _waitForPendingRenewal(context.version);
              _checkCancellation(options);
            }

            sessionTokens.requireCurrent(context.version);

            if (!context.canUseSession) {
              // Preserve intentionally unauthenticated requests,
              // but never upgrade them to a subsequently accepted
              // session after waiting for authentication work.
              if (waitedForRenewal) {
                throw const ObsoleteSessionOperation();
              }

              handler.next(options);
              return;
            }

            final snapshot = sessionTokens.activeCredentialSnapshot;

            if (snapshot == null ||
                snapshot.lifecycleVersion != context.version) {
              throw const SessionStorageException();
            }

            context.sentSnapshot = snapshot;

            options.headers['Authorization'] = 'Bearer ${snapshot.accessToken}';

            handler.next(options);
          } on DioException catch (error) {
            handler.reject(error);
          } catch (error) {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.unknown,
                error: error,
              ),
            );
          }
        },
      ),
    );
  }

  static const String _contextKey = 'roadassist_session_context';

  static const Duration _logoutConnectTimeout = Duration(seconds: 5);
  static const Duration _logoutSendTimeout = Duration(seconds: 5);
  static const Duration _logoutReceiveTimeout = Duration(seconds: 10);

  final SessionTokenCoordinator sessionTokens;
  final Dio _dio;

  RuntimeSessionRenewal? _runtimeRenewalCallback;
  Future<void>? _renewalFuture;
  int? _renewalVersion;

  void setRuntimeRenewalCallback(RuntimeSessionRenewal callback) {
    if (_runtimeRenewalCallback != null) {
      throw StateError(
        'The runtime renewal callback has already been configured.',
      );
    }

    _runtimeRenewalCallback = callback;
  }

  bool _isBackendOrigin(Uri uri) {
    final backend = Uri.parse(ApiConfig.baseUrl);

    return uri.userInfo.isEmpty &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.scheme.toLowerCase() == backend.scheme.toLowerCase() &&
        uri.host.toLowerCase() == backend.host.toLowerCase() &&
        uri.port == backend.port;
  }

  void _removeAuthorization(Map<String, dynamic> headers) {
    final headerNames = headers.keys.toList(growable: false);

    for (final name in headerNames) {
      if (name.toLowerCase() == 'authorization') {
        headers.remove(name);
      }
    }
  }

  void _prepareCapturedLogout(
    RequestOptions options,
    _CapturedLogoutContext context,
  ) {
    final expectedUri = Uri.parse(ApiConfig.baseUrl)
        .resolve(ApiConfig.logoutEndpoint);

    if (options.method.toUpperCase() != 'POST' ||
        !_isBackendOrigin(options.uri) ||
        options.uri != expectedUri) {
      throw const ApiException(
        'An invalid captured logout request was rejected.',
      );
    }

    final credentials = context.consume();
    final accessToken = credentials.accessToken;
    final refreshToken = credentials.refreshToken;

    if (accessToken.trim().isEmpty ||
        refreshToken.trim().isEmpty ||
        accessToken.contains('\r') ||
        accessToken.contains('\n')) {
      throw const ApiException(
        'The captured logout credentials are incomplete or invalid.',
      );
    }

    options.connectTimeout = _logoutConnectTimeout;
    options.sendTimeout = _logoutSendTimeout;
    options.receiveTimeout = _logoutReceiveTimeout;

    options.followRedirects = false;
    options.maxRedirects = 0;

    options.contentType = Headers.jsonContentType;
    options.responseType = ResponseType.json;
    options.receiveDataWhenStatusError = true;

    // This backend confirms refresh-token revocation with HTTP 200.
    // Do not inherit a permissive injected validateStatus callback.
    options.validateStatus = (status) => status == 200;

    options.headers['Accept'] = 'application/json';
    options.headers['Authorization'] = 'Bearer $accessToken';

    // Rebuild the body from the captured session only.
    options.data = <String, dynamic>{'refresh': refreshToken};
  }

  void _checkCancellation(RequestOptions options) {
    if (options.cancelToken?.isCancelled ?? false) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.cancel,
      );
    }
  }

  _SessionRequestContext _newContext({
    bool isStaged = false,
    String? stagedAccessToken,
  }) {
    final version = sessionTokens.version;
    final snapshot = sessionTokens.activeCredentialSnapshot;

    final renewalForThisLifecycle =
        _renewalFuture != null && _renewalVersion == version;

    return _SessionRequestContext(
      version: version,
      canUseSession: snapshot != null || renewalForThisLifecycle,
      isStaged: isStaged,
      stagedAccessToken: stagedAccessToken,
    );
  }

  void _requireCurrentResult(_SessionRequestContext context) {
    if (context.guardsLifecycle) {
      sessionTokens.requireCurrent(context.version);
    }
  }

  Future<void> _waitForPendingRenewal(int version) async {
    final pending = _renewalFuture;
    final pendingVersion = _renewalVersion;

    if (pending == null) {
      return;
    }

    try {
      await pending;
    } catch (_) {
      if (pendingVersion == version) {
        rethrow;
      }

      // A newer account may be waiting for an obsolete operation
      // from the previous lifecycle to finish. That old failure
      // must not invalidate the newer account.
    }

    sessionTokens.requireCurrent(version);
  }

  Future<void> _renewForSnapshot(SessionCredentialSnapshot sent) async {
    sessionTokens.requireCurrent(sent.lifecycleVersion);

    while (_renewalFuture != null) {
      await _waitForPendingRenewal(sent.lifecycleVersion);
    }

    sessionTokens.requireCurrent(sent.lifecycleVersion);

    final current = sessionTokens.activeCredentialSnapshot;

    if (current == null || current.lifecycleVersion != sent.lifecycleVersion) {
      throw const SessionStorageException();
    }

    if (current.revision > sent.revision) {
      // Another request already renewed these credentials.
      return;
    }

    if (current.revision != sent.revision) {
      throw const ObsoleteSessionOperation();
    }

    final callback = _runtimeRenewalCallback;

    if (callback == null) {
      throw const ApiException('Session renewal is not configured.');
    }

    final version = sent.lifecycleVersion;
    late final Future<void> tracked;

    // Publish the gate before invoking the callback. The callback
    // can synchronously begin work that hides active credentials.
    tracked =
        Future<void>.microtask(() async {
          sessionTokens.requireCurrent(version);

          await callback(version: version);

          sessionTokens.requireCurrent(version);

          final renewed = sessionTokens.activeCredentialSnapshot;

          if (renewed == null ||
              renewed.lifecycleVersion != version ||
              renewed.revision <= sent.revision) {
            throw const SessionStorageException();
          }
        }).whenComplete(() {
          if (identical(_renewalFuture, tracked)) {
            _renewalFuture = null;
            _renewalVersion = null;
          }
        });

    _renewalVersion = version;
    _renewalFuture = tracked;

    await tracked;
  }

  bool _canRenewGet(_SessionRequestContext context, RequestOptions options) {
    return _runtimeRenewalCallback != null &&
        context.isProtected &&
        !context.isStaged &&
        !context.isRetry &&
        context.sentSnapshot != null &&
        options.method.toUpperCase() == 'GET' &&
        options.data == null &&
        _isBackendOrigin(options.uri) &&
        !ApiConfig.isPublicEndpoint(options.uri.path) &&
        ApiConfig.isAutoRefreshGetEndpoint(options.uri.path);
  }

  void _throwIfUnauthorized(Response<dynamic> response) {
    // Also handle injected Dio configurations that accept 401
    // through validateStatus.
    if (response.statusCode == 401) {
      throw DioException(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
      );
    }
  }

  Future<Response<dynamic>> _send(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool isStaged = false,
    String? stagedAccessToken,
    bool preserveDiagnosticErrorBody = false,
  }) async {
    final context = _newContext(
      isStaged: isStaged,
      stagedAccessToken: stagedAccessToken,
    );

    try {
      final response = await _dio.request<dynamic>(
        path,
        data: data,
        queryParameters: queryParameters,
        options: Options(
          method: method,
          extra: {_contextKey: context},
          contentType: preserveDiagnosticErrorBody
              ? Headers.jsonContentType
              : null,
          validateStatus: preserveDiagnosticErrorBody
              ? (status) =>
                    status == 200 ||
                    status == 201 ||
                    (status != null && status >= 400 && status < 600)
              : null,
        ),
      );

      _requireCurrentResult(context);
      _throwIfUnauthorized(response);

      return response;
    } on DioException catch (error) {
      _requireCurrentResult(context);

      if (error.type != DioExceptionType.badResponse ||
          error.response?.statusCode != 401 ||
          !_canRenewGet(context, error.requestOptions)) {
        rethrow;
      }

      _checkCancellation(error.requestOptions);

      final sent = context.sentSnapshot!;

      await _renewForSnapshot(sent);

      sessionTokens.requireCurrent(context.version);
      _checkCancellation(error.requestOptions);

      final retryContext = _SessionRequestContext(
        version: context.version,
        canUseSession: true,
        isRetry: true,
      );

      final retryHeaders = Map<String, dynamic>.from(
        error.requestOptions.headers,
      );

      _removeAuthorization(retryHeaders);

      final retryExtra = Map<String, dynamic>.from(error.requestOptions.extra);

      retryExtra[_contextKey] = retryContext;

      // Preserve the original resolved path, query parameters,
      // timeouts, cancellation token, and other request options.
      final retryOptions = error.requestOptions.copyWith(
        headers: retryHeaders,
        extra: retryExtra,
      );

      // Deliberately do not call _send() again. There is no
      // recursive recovery path for this replay.
      try {
        final response = await _dio.fetch<dynamic>(retryOptions);

        _requireCurrentResult(retryContext);
        _throwIfUnauthorized(response);

        return response;
      } on DioException {
        _requireCurrentResult(retryContext);
        rethrow;
      }
    }
  }

  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    return _performRequest(
      () => _send('GET', path, queryParameters: queryParameters),
    );
  }

  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) {
    return _performRequest(
      () => _send('GET', path, isStaged: true, stagedAccessToken: accessToken),
    );
  }

  Future<Response<dynamic>> logoutWithCapturedCredentials(
    LogoutCredentialSnapshot credentials,
  ) async {
    try {
      return await _performRequest(() async {
        final logoutUri = Uri.parse(ApiConfig.baseUrl)
            .resolve(ApiConfig.logoutEndpoint);

        final response = await _dio.request<dynamic>(
          logoutUri.toString(),
          options: Options(
            method: 'POST',
            extra: {_contextKey: _CapturedLogoutContext(credentials)},
          ),
        );

        // Django confirms successful logout with HTTP 200.
        if (response.statusCode != 200) {
          throw DioException(
            requestOptions: response.requestOptions,
            response: response,
            type: DioExceptionType.badResponse,
          );
        }

        return response;
      });
    } on ApiException catch (error) {
      // Network and local validation errors already use safe messages.
      if (error.statusCode == null) {
        rethrow;
      }

      // Do not expose backend-returned token values or field errors.
      // Preserve the HTTP status for AuthService.
      throw ApiException(
        'The server could not confirm logout.',
        statusCode: error.statusCode,
      );
    }
  }

  Future<Response<dynamic>> post(String path, {Object? data}) {
    return _performRequest(() => _send('POST', path, data: data));
  }

  /// Keep structured diagnostic error guidance available to its service.
  /// This is a fixed protected POST, not a generic status-mapping override.
  Future<Response<dynamic>> postStructuredDiagnostics(
    Map<String, Object> data,
  ) {
    return _performRequest(
      () => _send(
        'POST',
        ApiConfig.diagnosticTroubleshootEndpoint,
        data: data,
        preserveDiagnosticErrorBody: true,
      ),
    );
  }

  /// Save a skipped-troubleshooting report.
  ///
  /// Preserve the response body when Django confirms a save
  /// but cannot return the complete report (HTTP 503).
  /// Never automatically retry a protected POST.
  Future<Response<dynamic>> postSkippedDiagnostics(Map<String, Object> data) {
    return _performRequest(
      () => _send(
        'POST',
        ApiConfig.diagnosticSkipEndpoint,
        data: data,
        preserveDiagnosticErrorBody: true,
      ),
    );
  }

  Future<Response<dynamic>> patch(String path, {Object? data}) {
    return _performRequest(() => _send('PATCH', path, data: data));
  }

  Future<Response<dynamic>> delete(String path, {Object? data}) {
    return _performRequest(() => _send('DELETE', path, data: data));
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
      // Dio wraps exceptions rejected by request interceptors.
      // Preserve intentional session errors instead of converting
      // them into misleading connection failures.
      final cause = error.error;

      if (cause is ApiException) {
        throw cause;
      }

      if (cause is ObsoleteSessionOperation) {
        throw cause;
      }

      if (cause is SessionStorageException) {
        throw cause;
      }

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
