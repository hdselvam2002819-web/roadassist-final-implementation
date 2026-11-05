import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/models/user_model.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Fictional labels only. None are real credentials.
const _accessA = 'account-read-fixture-access-a';
const _refreshA = 'account-read-fixture-refresh-a';
const _renewedA = 'account-read-fixture-renewed-a';
const _accessB = 'account-read-fixture-access-b';
const _refreshB = 'account-read-fixture-refresh-b';

const _private = 'fictional-private-account-read-diagnostic';
const _oldImage = '/media/profile_images/account_read_old.png';
const _newImage = '/media/profile_images/account_read_new.png';

const _invalidMessage =
    'The server returned incomplete or invalid account information. '
    'Please try again.';

const _unexpectedStatusMessage =
    'The server did not confirm the account information. '
    'Please try again.';

const _limit = Duration(seconds: 5);

const _sensitiveLabels = [
  _accessA,
  _refreshA,
  _renewedA,
  _accessB,
  _refreshB,
  _private,
];

Map<String, dynamic> _account({
  int id = 101,
  String role = 'driver',
  bool verified = true,
  String? image = _oldImage,
}) {
  return {
    'id': id,
    'username': 'fictional_account_read_$id',
    'email': 'account$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': verified,
    'profile_image': image,
  };
}

Map<String, Object?> _publicFields(UserModel user) {
  return {
    'id': user.id,
    'username': user.username,
    'email': user.email,
    'role': user.role,
    'phone_number': user.phoneNumber,
    'is_email_verified': user.isEmailVerified,
    'profile_image': user.profileImage,
  };
}

void _expectUser(UserModel user, Map<String, dynamic> expected) {
  expect(_publicFields(user), {
    'id': expected['id'],
    'username': expected['username'],
    'email': expected['email'],
    'role': expected['role'],
    'phone_number': expected['phone_number'],
    'is_email_verified': expected['is_email_verified'],
    'profile_image': expected['profile_image'],
  });
}

void _expectNoSensitiveText(String text) {
  for (final value in _sensitiveLabels) {
    expect(text, isNot(contains(value)));
  }
}

Matcher _apiStatus(int? status) {
  return throwsA(
    isA<ApiException>().having(
      (error) => error.statusCode,
      'HTTP status',
      status,
    ),
  );
}

Matcher _invalidResponse() {
  return throwsA(
    isA<ApiException>()
        .having((error) => error.statusCode, 'HTTP status', 200)
        .having((error) => error.userMessage, 'safe message', _invalidMessage)
        .having((error) => error.fieldErrors, 'field errors', isEmpty),
  );
}

Future<ApiException> _captureApiFailure(Future<Object?> future) async {
  try {
    await future;
  } on ApiException catch (error) {
    return error;
  }

  throw StateError('Expected an ApiException.');
}

class _Unprintable {
  @override
  String toString() {
    throw StateError('Response diagnostics must not be stringified.');
  }
}

class _Gate {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future.timeout(_limit);

  Future<void> pause() {
    if (!_entered.isCompleted) {
      _entered.complete();
    }

    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) {
      _released.complete();
    }
  }
}

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;
  bool failNextAccessWrite = false;

  int clearCalls = 0;
  final events = <String>[];

  @override
  Future<String?> readAccessToken() async {
    events.add('read-access');
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read-refresh');
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    events.add('read-marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    events.add('write-marker:$suppressed');
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    events.add('write-access:start');

    if (failNextAccessWrite) {
      failNextAccessWrite = false;
      throw StateError(_private);
    }

    access = token;
    events.add('write-access:done');
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    events.add('write-refresh');
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    events.add('delete-access');
    access = null;
    events.add('delete-refresh');
    refresh = null;
    events.add('clear:done');
  }
}

class _StubCall {
  _StubCall(this.path, Map<String, dynamic>? query)
    : query = query == null ? null : Map<String, dynamic>.from(query);

  final String path;
  final Map<String, dynamic>? query;
}

/// Direct service-boundary fake.
///
/// Used for malformed Dart values and statuses that cannot be delivered
/// through an ordinary HTTP/JSON exchange. It does not test interceptors.
class _ReadStubApi extends ApiClient {
  _ReadStubApi(super.storage, {required Dio dio, required this.body})
    : super(dio: dio);

  Object? body;
  int? status = 200;
  Object? failure;

  final calls = <_StubCall>[];

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    calls.add(_StubCall(path, queryParameters));

    final error = failure;

    if (error != null) {
      throw error;
    }

    return Response<dynamic>(
      requestOptions: RequestOptions(method: 'GET', path: path),
      statusCode: status,
      data: body,
    );
  }
}

class _Reply {
  const _Reply({
    this.status = 200,
    this.body,
    this.failure,
    this.gate,
    this.expectedAccess,
  });

  final int status;
  final Object? body;
  final DioExceptionType? failure;
  final _Gate? gate;

  // Fictional access label expected on this particular /me/ request.
  final String? expectedAccess;
}

class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      uri = options.uri,
      data = options.data is Map
          ? Map<Object?, Object?>.from(options.data as Map)
          : options.data,
      headers = Map<String, dynamic>.from(options.headers),
      followRedirects = options.followRedirects;

  final String method;
  final Uri uri;
  final Object? data;
  final Map<String, dynamic> headers;
  final bool followRedirects;

  String get path => uri.path;

  List<String> get authorizationValues {
    return headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();
  }

  String? get authorization {
    final values = authorizationValues;
    return values.length == 1 ? values.single : null;
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final Future<ResponseBody> Function(RequestOptions, _Call) respond;
  final calls = <_Call>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final call = _Call(options);
    calls.add(call);

    if (requestStream != null) {
      await for (final _ in requestStream) {
        // Drain entirely in memory.
      }
    }

    return respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({
    bool direct = false,
    String role = 'driver',
    bool enableRenewal = true,
    bool permissiveStatuses = false,
  }) : accountA = _account(role: role),
       accountB = _account(id: 202, role: 'provider') {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        validateStatus: permissiveStatuses ? (_) => true : null,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
      ),
    );

    adapter = _Adapter(_respond);
    dio.httpClientAdapter = adapter;

    api = direct
        ? _ReadStubApi(storage, dio: dio, body: accountA)
        : ApiClient(storage, dio: dio);

    auth = AuthService(api, storage);
    session = SessionController(auth);

    session.addListener(() => notifications++);

    if (enableRenewal) {
      api.setRuntimeRenewalCallback(({required int version}) {
        runtimeCallbacks++;
        return session.renewAuthenticatedSession(version: version);
      });
    }

    addTearDown(close);
  }

  final storage = _MemoryStorage();
  final Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;

  late final Dio dio;
  late final _Adapter adapter;
  late final ApiClient api;
  late final AuthService auth;
  late final SessionController session;

  final meReplies = <_Reply>[];
  _Reply? refreshReply;

  int notifications = 0;
  int runtimeCallbacks = 0;

  final unexpectedRequests = <String>[];
  final _gates = <_Gate>[];
  final _settled = <Future<void>>[];

  bool _closed = false;

  SessionTokenCoordinator get tokens => api.sessionTokens;
  _ReadStubApi get stub => api as _ReadStubApi;

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);

    if (_closed) {
      result.release();
    }

    return result;
  }

  Future<T> track<T>(Future<T> work) {
    final originalObserved = work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    final guarded = work.timeout(_limit);

    final guardedObserved = guarded.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    _settled.addAll([originalObserved, guardedObserved]);

    return guarded;
  }

  Future<UserModel> read() => track(auth.getCurrentUser());

  Future<void> login({bool asB = false}) async {
    final account = asB ? accountB : accountA;

    expect(
      await track(
        session.login(
          email: account['email'] as String,
          password: 'fictional-login-input',
        ),
      ),
      isTrue,
    );

    expect(session.isAuthenticated, isTrue);
    expect(session.currentUser?.id, asB ? 202 : 101);
  }

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  void _require(bool condition, String description) {
    if (!condition) {
      unexpectedRequests.add(description);
      throw StateError(description);
    }
  }

  Future<ResponseBody> _apply(RequestOptions options, _Reply reply) async {
    // Freeze before pausing so account switching cannot rewrite a response.
    final encoded = jsonEncode(reply.body);

    if (reply.gate != null) {
      await reply.gate!.pause();
    }

    final failure = reply.failure;

    if (failure != null) {
      throw DioException(
        requestOptions: options,
        type: failure,
        message: _private,
      );
    }

    return ResponseBody.fromString(
      encoded,
      reply.status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  Future<ResponseBody> _respond(RequestOptions options, _Call call) async {
    final configured = Uri.parse(ApiConfig.baseUrl);

    _require(
      call.uri.scheme == configured.scheme &&
          call.uri.host == configured.host &&
          call.uri.port == configured.port,
      'Unexpected HTTP destination.',
    );

    _require(call.uri.query.isEmpty, 'Unexpected query parameters.');

    _require(!call.followRedirects, 'API redirects must remain disabled.');

    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      _require(
        call.authorizationValues.isEmpty,
        'Login unexpectedly carried Authorization.',
      );

      final data = call.data;
      _require(data is Map, 'Unexpected Login request body.');

      final fields = data as Map;
      final email = fields['email'];

      _require(
        email == accountA['email'] || email == accountB['email'],
        'Unexpected fictional Login identity.',
      );

      final asB = email == accountB['email'];

      return _apply(
        options,
        _Reply(
          body: {
            'access': asB ? _accessB : _accessA,
            'refresh': asB ? _refreshB : _refreshA,
            'user': asB ? accountB : accountA,
          },
        ),
      );
    }

    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      _require(
        call.authorizationValues.isEmpty,
        'Refresh unexpectedly carried Authorization.',
      );

      final data = call.data;
      _require(data is Map, 'Unexpected refresh request body.');
      _require(
        (data as Map)['refresh'] == _refreshA,
        'Unexpected fictional refresh identity.',
      );

      return _apply(
        options,
        refreshReply ?? const _Reply(body: {'access': _renewedA}),
      );
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      _require(call.data == null, 'Account GET unexpectedly carried a body.');
      _require(
        call.authorizationValues.length == 1,
        'Account GET must carry exactly one Authorization value.',
      );

      final authorization = call.authorization;

      _require(
        authorization == 'Bearer $_accessA' ||
            authorization == 'Bearer $_renewedA' ||
            authorization == 'Bearer $_accessB',
        'Unexpected fictional account-read credential.',
      );

      final reply = meReplies.isNotEmpty
          ? meReplies.removeAt(0)
          : _Reply(
              body: authorization == 'Bearer $_accessB' ? accountB : accountA,
            );

      if (reply.expectedAccess != null) {
        _require(
          authorization == 'Bearer ${reply.expectedAccess}',
          'Account reply reached under an unexpected credential.',
        );
      }

      return _apply(options, reply);
    }

    if (call.method == 'POST' && call.path == ApiConfig.logoutEndpoint) {
      final authorization = call.authorization;

      _require(
        call.authorizationValues.length == 1 &&
            (authorization == 'Bearer $_accessA' ||
                authorization == 'Bearer $_renewedA' ||
                authorization == 'Bearer $_accessB'),
        'Unexpected captured Logout credential.',
      );

      final data = call.data;
      _require(data is Map, 'Unexpected Logout request body.');

      final expectedRefresh = authorization == 'Bearer $_accessB'
          ? _refreshB
          : _refreshA;

      _require(
        (data as Map)['refresh'] == expectedRefresh,
        'Logout access and refresh identities did not match.',
      );

      return _apply(
        options,
        const _Reply(body: {'message': 'Fictional Logout confirmed.'}),
      );
    }

    unexpectedRequests.add('${call.method} ${call.path}');
    throw StateError('Unexpected isolated-test request.');
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }

    _closed = true;

    for (final gate in _gates) {
      gate.release();
    }

    try {
      var drained = 0;

      while (drained < _settled.length) {
        final batch = _settled.sublist(drained);
        drained = _settled.length;
        await Future.wait<void>(batch).timeout(_limit);
      }

      expect(unexpectedRequests, isEmpty);
      expect(meReplies, isEmpty);
    } finally {
      session.dispose();
      tokens.dispose();
      dio.close(force: true);
    }
  }
}

Map<String, Object?> _state(_Harness h) {
  return {
    'version': h.tokens.version,
    'credentialRevision': h.tokens.activeCredentialSnapshot?.revision,
    'pair': h.tokens.activeTokens,
    'access': h.storage.access,
    'refresh': h.storage.refresh,
    'marker': h.storage.marker,
    'clearCalls': h.storage.clearCalls,
    'storageEvents': List<String>.from(h.storage.events),
    'user': h.session.currentUser,
    'status': h.session.status,
    'loading': h.session.isLoading,
    'error': h.session.errorMessage,
    'photoRevision': h.session.acceptedProfilePhotoRevision,
    'scope': h.session.captureProfileAccountScope(),
    'notifications': h.notifications,
  };
}

void _expectDirectReadOnly(_Harness h) {
  expect(h.stub.calls, hasLength(1));
  expect(h.stub.calls.single.path, ApiConfig.meEndpoint);
  expect(h.stub.calls.single.query, isNull);

  expect(h.adapter.calls, isEmpty);
  expect(h.storage.events, isEmpty);
  expect(h.storage.clearCalls, 0);
  expect(h.tokens.version, 0);
  expect(h.tokens.activeTokens, isNull);
  expect(h.runtimeCallbacks, 0);
  expect(h.notifications, 0);
  expect(h.session.currentUser, isNull);
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.acceptedProfilePhotoRevision, 0);
  expect(h.session.captureProfileAccountScope(), isNull);
}

void _expectHttpCounts(
  _Harness h, {
  int login = 1,
  int me = 2,
  int refresh = 0,
  int logout = 0,
}) {
  expect(h.callsAt(ApiConfig.loginEndpoint), hasLength(login));
  expect(h.callsAt(ApiConfig.meEndpoint), hasLength(me));
  expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(refresh));
  expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(logout));
  expect(h.callsAt(ApiConfig.profileImageEndpoint), isEmpty);

  expect(h.adapter.calls, hasLength(login + me + refresh + logout));
  expect(h.unexpectedRequests, isEmpty);
}

Map<String, Object?> _malformedBodies() {
  final cases = <String, Object?>{
    'null top level': null,
    'list top level': <Object?>[],
    'string top level': 'fictional $_private',
    'number top level': 17,
    'boolean top level': true,
    'unprintable top level': _Unprintable(),
    'nested-only user': {'user': _account()},
    'non-string map key': <Object?, Object?>{..._account(), 7: _private},
  };

  for (final field in [
    'id',
    'username',
    'email',
    'role',
    'phone_number',
    'is_email_verified',
    'profile_image',
  ]) {
    final body = _account()..remove(field);
    cases['missing $field'] = body;
  }

  final invalidIds = <Object?>[
    null,
    '101',
    101.5,
    0,
    -1,
    true,
    <Object?>[],
    <String, Object?>{},
  ];

  for (var index = 0; index < invalidIds.length; index++) {
    cases['invalid ID $index'] = {..._account(), 'id': invalidIds[index]};
  }

  final wrongTypes = <Object?>[
    null,
    1,
    1.5,
    true,
    <Object?>[],
    <String, Object?>{},
    _Unprintable(),
  ];

  for (final field in ['username', 'email', 'phone_number']) {
    for (var index = 0; index < wrongTypes.length; index++) {
      cases['wrong $field type $index'] = {
        ..._account(),
        field: wrongTypes[index],
      };
    }
  }

  final invalidRoles = <Object?>[
    null,
    1,
    true,
    <Object?>[],
    <String, Object?>{},
    '',
    'unknown',
    'Driver',
    'PROVIDER',
    'Admin',
    ' driver',
    'provider ',
    'admin\n',
  ];

  for (var index = 0; index < invalidRoles.length; index++) {
    cases['invalid role $index'] = {..._account(), 'role': invalidRoles[index]};
  }

  final invalidVerification = <Object?>[
    null,
    'true',
    'false',
    0,
    1,
    <Object?>[],
    <String, Object?>{},
  ];

  for (var index = 0; index < invalidVerification.length; index++) {
    cases['invalid verification $index'] = {
      ..._account(),
      'is_email_verified': invalidVerification[index],
    };
  }

  final invalidImages = <Object?>[
    '',
    ' ',
    '\n\t',
    1,
    1.5,
    true,
    false,
    <Object?>[],
    <String, Object?>{},
    _Unprintable(),
  ];

  for (var index = 0; index < invalidImages.length; index++) {
    cases['invalid image $index'] = {
      ..._account(),
      'profile_image': invalidImages[index],
    };
  }

  return cases;
}

Future<void> _expectPrivateLogsAbsent(Future<void> Function() action) async {
  final previousDebugPrint = debugPrint;
  final lines = <String>[];

  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) {
      lines.add(message);
    }
  };

  try {
    await action();
  } finally {
    debugPrint = previousDebugPrint;
    _expectNoSensitiveText(lines.join('\n'));
  }
}

void main() {
  group('Direct authoritative response contract', () {
    for (final role in ['driver', 'provider', 'admin']) {
      test(
        'valid $role preserves all account fields without publication',
        () async {
          final h = _Harness(direct: true, role: role);
          final before = _state(h);

          final user = await h.read();

          _expectUser(user, h.accountA);
          expect(_state(h), equals(before));
          _expectDirectReadOnly(h);
        },
      );
    }

    for (final image in <String?>[
      null,
      _oldImage,
      Uri.parse(ApiConfig.baseUrl)
          .resolve('/media/profile_images/account_read_absolute.png')
          .toString(),
      'https://metadata-only.invalid/profile-photo.png',
    ]) {
      test(
        'preserves image metadata ${image ?? 'null'} without fetching it',
        () async {
          final h = _Harness(direct: true);
          final body = _account(image: image);
          h.stub.body = body;

          final user = await h.read();

          _expectUser(user, body);
          expect(user.profileImage, image);
          _expectDirectReadOnly(h);
        },
      );
    }

    test(
      'verification false remains false and is not fabricated as HTTP 401',
      () async {
        final h = _Harness(direct: true);
        final body = _account(verified: false);
        h.stub.body = body;

        final user = await h.read();

        _expectUser(user, body);
        expect(user.isEmailVerified, isFalse);
        _expectDirectReadOnly(h);
      },
    );

    test(
      'string values are preserved without new registration validation',
      () async {
        final h = _Harness(direct: true);
        final body = {
          ..._account(),
          'username': '  fictional name  ',
          'email': '  fictional@example.test  ',
          'phone_number': '',
        };

        h.stub.body = body;

        final user = await h.read();

        _expectUser(user, body);
        _expectDirectReadOnly(h);
      },
    );

    test(
      'ignores extra backend values without inspecting or retaining them',
      () async {
        final h = _Harness(direct: true);

        h.stub.body = {
          ...h.accountA,
          'access': _accessA,
          'refresh': _refreshA,
          'backend_debug': _private,
          'unreadable_extra': _Unprintable(),
          'field_errors': {
            'fictional': [_private],
          },
        };

        final user = await h.read();

        // UserModel exposes the seven declared account fields, not a raw
        // response/extra-fields bag. Check every actual public data field.
        _expectUser(user, h.accountA);
        expect(_publicFields(user), hasLength(7));
        _expectNoSensitiveText(jsonEncode(_publicFields(user)));

        _expectDirectReadOnly(h);
      },
    );

    for (final entry in _malformedBodies().entries) {
      test('${entry.key} produces a sanitized HTTP-200 ApiException', () async {
        final h = _Harness(direct: true);
        h.stub.body = entry.value;

        final before = _state(h);
        final error = await _captureApiFailure(h.read());

        expect(error.statusCode, 200);
        expect(error.userMessage, _invalidMessage);
        expect(error.fieldErrors, isEmpty);
        expect(error.statusCode, isNot(401));
        _expectNoSensitiveText(error.toString());

        expect(_state(h), equals(before));
        _expectDirectReadOnly(h);
      });
    }

    for (final status in <int?>[
      null,
      199,
      201,
      202,
      204,
      206,
      301,
      302,
      400,
      401,
      403,
      429,
      500,
      503,
    ]) {
      test(
        'direct response status $status is not accepted as HTTP 200',
        () async {
          final h = _Harness(direct: true);
          h.stub
            ..status = status
            ..body = {...h.accountA, 'backend_debug': _private};

          final error = await _captureApiFailure(h.read());

          expect(error.statusCode, status);
          expect(error.userMessage, _unexpectedStatusMessage);
          expect(error.fieldErrors, isEmpty);
          _expectNoSensitiveText(error.toString());

          _expectDirectReadOnly(h);
        },
      );
    }
  });

  group('Existing exceptions propagate unchanged', () {
    for (final status in [401, 403, 429, 500, 503]) {
      test(
        'upstream ApiException $status retains identity and status',
        () async {
          final h = _Harness(direct: true);

          final original = ApiException(
            'Fictional upstream classification.',
            statusCode: status,
            fieldErrors: const {
              'fixture': ['Fictional existing field error.'],
            },
          );

          h.stub.failure = original;

          await expectLater(h.read(), throwsA(same(original)));

          expect(original.statusCode, status);
          _expectDirectReadOnly(h);
        },
      );
    }

    for (final message in [
      'The request timed out. Please try again.',
      'Unable to connect. Please try again.',
    ]) {
      test('existing network classification "$message" is preserved', () async {
        final h = _Harness(direct: true);
        final original = ApiException(message);

        h.stub.failure = original;

        await expectLater(h.read(), throwsA(same(original)));

        expect(original.statusCode, isNull);
        _expectDirectReadOnly(h);
      });
    }

    test('ObsoleteSessionOperation propagates unchanged', () async {
      final h = _Harness(direct: true);
      const original = ObsoleteSessionOperation();

      h.stub.failure = original;

      await expectLater(h.read(), throwsA(same(original)));
      _expectDirectReadOnly(h);
    });

    test('SessionStorageException propagates unchanged', () async {
      final h = _Harness(direct: true);
      const original = SessionStorageException();

      h.stub.failure = original;

      await expectLater(h.read(), throwsA(same(original)));
      _expectDirectReadOnly(h);
    });

    test('unexpected programming Error is not swallowed', () async {
      final h = _Harness(direct: true);
      final original = StateError('Fictional programming error.');

      h.stub.failure = original;

      await expectLater(h.read(), throwsA(same(original)));
      _expectDirectReadOnly(h);
    });
  });

  group('Real ApiClient with in-memory HTTP transport', () {
    for (final role in ['driver', 'provider', 'admin']) {
      test(
        '$role normal read sends one authenticated GET without publication',
        () async {
          final h = _Harness(role: role);
          await h.login();

          final before = _state(h);
          final body = {
            ...h.accountA,
            'username': 'read_only_fictional_name',
            'phone_number': '0000000001',
            'profile_image': _newImage,
          };

          h.meReplies.add(_Reply(body: body, expectedAccess: _accessA));

          final result = await h.read();

          _expectUser(result, body);
          expect(_state(h), equals(before));
          expect(h.session.acceptedProfilePhotoRevision, 1);
          expect(h.runtimeCallbacks, 0);

          final reads = h.callsAt(ApiConfig.meEndpoint);
          expect(reads, hasLength(2));
          expect(reads.last.method, 'GET');
          expect(
            reads.last.uri,
            Uri.parse(ApiConfig.baseUrl).resolve(ApiConfig.meEndpoint),
          );
          expect(reads.last.authorizationValues, ['Bearer $_accessA']);

          if (role == 'admin') {
            expect(h.session.captureProfileAccountScope(), isNull);
            expect(h.session.canMutateProfileImage, isFalse);
          }

          _expectHttpCounts(h);
        },
      );
    }

    test(
      'typed differing account data is not published or authorized',
      () async {
        final h = _Harness();
        await h.login();

        final before = _state(h);
        final body = {...h.accountB, 'is_email_verified': false};

        h.meReplies.add(_Reply(body: body, expectedAccess: _accessA));

        final result = await h.read();

        expect(result.id, 202);
        expect(result.role, 'provider');
        expect(result.isEmailVerified, isFalse);

        // This method parses account data; it does not decide whether a
        // returned identity may replace the accepted controller identity.
        expect(_state(h), equals(before));
        expect(h.session.currentUser?.id, 101);
        expect(h.session.currentUser?.isEmailVerified, isTrue);
        expect(h.session.acceptedProfilePhotoRevision, 1);

        _expectHttpCounts(h);
      },
    );

    test(
      'malformed HTTP 200 retains tokens, session and photo revision',
      () async {
        final h = _Harness();
        await h.login();

        final before = _state(h);
        final malformed = Map<String, dynamic>.from(h.accountA)
          ..remove('profile_image');

        malformed['backend_debug'] = _private;
        malformed['access'] = _accessA;
        malformed['refresh'] = _refreshA;

        h.meReplies.add(_Reply(body: malformed, expectedAccess: _accessA));

        await expectLater(h.read(), _invalidResponse());

        expect(_state(h), equals(before));
        expect(h.storage.clearCalls, 0);
        expect(h.runtimeCallbacks, 0);

        _expectHttpCounts(h);
      },
    );

    for (final status in [201, 202, 204]) {
      test(
        'Dio-accepted success status $status is rejected by AuthService',
        () async {
          final h = _Harness();
          await h.login();

          final before = _state(h);

          h.meReplies.add(
            _Reply(status: status, body: h.accountA, expectedAccess: _accessA),
          );

          final error = await _captureApiFailure(h.read());

          expect(error.statusCode, status);
          expect(error.userMessage, _unexpectedStatusMessage);
          expect(_state(h), equals(before));

          _expectHttpCounts(h);
        },
      );
    }

    test('permissive Dio status validation cannot accept HTTP 403', () async {
      final h = _Harness(permissiveStatuses: true);
      await h.login();

      final before = _state(h);

      h.meReplies.add(
        _Reply(status: 403, body: h.accountA, expectedAccess: _accessA),
      );

      final error = await _captureApiFailure(h.read());

      expect(error.statusCode, 403);
      expect(error.userMessage, _unexpectedStatusMessage);
      expect(_state(h), equals(before));

      _expectHttpCounts(h);
    });

    for (final status in [401, 403, 429, 500, 503]) {
      test(
        'HTTP $status preserves status without a configured renewal',
        () async {
          final h = _Harness(enableRenewal: false);
          await h.login();

          final before = _state(h);

          h.meReplies.add(
            _Reply(
              status: status,
              body: const {'detail': 'Fictional account-read failure.'},
              expectedAccess: _accessA,
            ),
          );

          await expectLater(h.read(), _apiStatus(status));

          expect(_state(h), equals(before));
          expect(h.runtimeCallbacks, 0);
          expect(h.storage.clearCalls, 0);

          _expectHttpCounts(h);
        },
      );
    }

    for (final failure in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
      DioExceptionType.connectionError,
    ]) {
      test(
        '$failure retains the existing mapped network classification',
        () async {
          final h = _Harness();
          await h.login();

          final before = _state(h);

          h.meReplies.add(_Reply(failure: failure, expectedAccess: _accessA));

          final error = await _captureApiFailure(h.read());

          expect(error.statusCode, isNull);
          expect(
            error.userMessage,
            failure == DioExceptionType.connectionError
                ? 'Unable to connect. Please try again.'
                : 'The request timed out. Please try again.',
          );
          _expectNoSensitiveText(error.toString());

          expect(_state(h), equals(before));
          expect(h.storage.clearCalls, 0);

          _expectHttpCounts(h);
        },
      );
    }

    test(
      'expired access renews once and replays once without read publication',
      () async {
        final h = _Harness();
        await h.login();

        final version = h.tokens.version;
        final revision = h.tokens.activeCredentialSnapshot!.revision;
        final scope = h.session.captureProfileAccountScope();
        final notifications = h.notifications;

        final returnedBody = {
          ...h.accountA,
          'username': 'ordinary_read_result',
          'profile_image': _newImage,
        };

        h.meReplies.addAll([
          const _Reply(
            status: 401,
            body: {'detail': 'Fictional expired access token.'},
            expectedAccess: _accessA,
          ),
          _Reply(body: h.accountA, expectedAccess: _renewedA),
          _Reply(body: returnedBody, expectedAccess: _renewedA),
        ]);

        final result = await h.read();

        _expectUser(result, returnedBody);

        expect(h.runtimeCallbacks, 1);
        expect(h.tokens.version, version);
        expect(h.tokens.activeCredentialSnapshot?.revision, revision + 1);
        expect(h.tokens.activeTokens?.validatedUserId, 101);
        expect(h.storage.access, _renewedA);
        expect(h.storage.refresh, _refreshA);
        expect(h.storage.clearCalls, 0);

        // Runtime renewal published its own verified account, but the
        // final ordinary-read result was not published by getCurrentUser().
        expect(h.session.currentUser?.username, h.accountA['username']);
        expect(h.session.currentUser?.profileImage, _oldImage);
        expect(h.session.acceptedProfilePhotoRevision, 1);
        expect(h.notifications, notifications + 1);
        expect(
          identical(h.session.captureProfileAccountScope(), scope),
          isTrue,
        );

        final reads = h.callsAt(ApiConfig.meEndpoint);

        expect(reads.map((call) => call.authorization).toList(), [
          'Bearer $_accessA', // Login's staged validation.
          'Bearer $_accessA', // Ordinary read, rejected.
          'Bearer $_renewedA', // Renewal's staged validation.
          'Bearer $_renewedA', // One ordinary replay.
        ]);

        final refresh = h.callsAt(ApiConfig.tokenRefreshEndpoint).single;
        expect(refresh.authorizationValues, isEmpty);
        expect(refresh.data, {'refresh': _refreshA});

        _expectHttpCounts(h, me: 4, refresh: 1);
      },
    );

    test('a second GET 401 does not initiate a second renewal', () async {
      final h = _Harness();
      await h.login();

      h.meReplies.addAll([
        const _Reply(status: 401, expectedAccess: _accessA),
        _Reply(body: h.accountA, expectedAccess: _renewedA),
        const _Reply(status: 401, expectedAccess: _renewedA),
      ]);

      await expectLater(h.read(), _apiStatus(401));

      expect(h.runtimeCallbacks, 1);
      expect(h.storage.access, _renewedA);
      expect(h.storage.refresh, _refreshA);
      expect(h.storage.clearCalls, 0);
      expect(h.session.acceptedProfilePhotoRevision, 1);

      // Current transport behavior: a final ordinary GET rejection is
      // returned to its caller. It is not itself a Logout operation.
      expect(h.session.isAuthenticated, isTrue);

      _expectHttpCounts(h, me: 4, refresh: 1);
    });

    for (final reply in [
      const _Reply(status: 429),
      const _Reply(status: 503),
      const _Reply(failure: DioExceptionType.receiveTimeout),
      const _Reply(failure: DioExceptionType.connectionError),
    ]) {
      test('temporary refresh ${reply.failure?.name ?? reply.status} '
          'does not delete recoverable credentials', () async {
        final h = _Harness();
        await h.login();

        final before = _state(h);

        h.meReplies.add(const _Reply(status: 401, expectedAccess: _accessA));
        h.refreshReply = reply;

        await expectLater(
          h.read(),
          _apiStatus(reply.failure == null ? reply.status : null),
        );

        expect(_state(h), equals(before));
        expect(h.runtimeCallbacks, 1);
        expect(h.storage.clearCalls, 0);

        _expectHttpCounts(h, refresh: 1);
      });
    }

    test(
      'confirmed refresh rejection retains existing controller cleanup',
      () async {
        final h = _Harness();
        await h.login();

        h.meReplies.add(const _Reply(status: 401, expectedAccess: _accessA));
        h.refreshReply = const _Reply(status: 401);

        await expectLater(h.read(), _apiStatus(401));

        expect(h.runtimeCallbacks, 1);
        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.currentUser, isNull);
        expect(h.session.acceptedProfilePhotoRevision, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);
        expect(h.storage.clearCalls, 1);

        _expectHttpCounts(h, refresh: 1);
      },
    );

    test(
      'renewed identity mismatch is not accepted as another account',
      () async {
        final h = _Harness();
        await h.login();

        h.meReplies.addAll([
          const _Reply(status: 401, expectedAccess: _accessA),
          _Reply(body: h.accountB, expectedAccess: _renewedA),
        ]);

        await expectLater(
          h.read(),
          throwsA(isA<SessionIdentityMismatchException>()),
        );

        expect(h.runtimeCallbacks, 1);
        expect(h.session.currentUser, isNull);
        expect(h.session.acceptedProfilePhotoRevision, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.clearCalls, 1);

        _expectHttpCounts(h, me: 3, refresh: 1);
      },
    );

    test(
      'renewal commit storage failure propagates without token deletion',
      () async {
        final h = _Harness();
        await h.login();

        h.meReplies.addAll([
          const _Reply(status: 401, expectedAccess: _accessA),
          _Reply(body: h.accountA, expectedAccess: _renewedA),
        ]);

        h.storage.failNextAccessWrite = true;

        await expectLater(h.read(), throwsA(isA<SessionStorageException>()));

        expect(h.runtimeCallbacks, 1);
        expect(h.session.status, SessionStatus.storageFailure);
        expect(h.session.currentUser, isNull);
        expect(h.session.acceptedProfilePhotoRevision, 1);
        expect(h.tokens.activeTokens, isNull);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);
        expect(h.storage.marker, isTrue);
        expect(h.storage.clearCalls, 0);

        _expectHttpCounts(h, me: 3, refresh: 1);
      },
    );

    for (final transition in [
      'external invalidation',
      'Account B Login',
      'fresh Account A Login',
      'Logout',
    ]) {
      test('$transition makes a paused old account read obsolete', () async {
        final h = _Harness();
        await h.login();

        final gate = h.gate();

        h.meReplies.add(
          _Reply(
            body: {
              ...h.accountA,
              'username': 'obsolete_read_name',
              'profile_image': _newImage,
            },
            expectedAccess: _accessA,
            gate: gate,
          ),
        );

        final checked = expectLater(
          h.read(),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        await gate.reached;

        switch (transition) {
          case 'external invalidation':
            h.tokens.beginLifecycle();
            break;
          case 'Account B Login':
            await h.login(asB: true);
            break;
          case 'fresh Account A Login':
            await h.login();
            break;
          case 'Logout':
            await h.track(h.session.logout());
            expect(h.session.logoutResult?.localCleanupVerified, isTrue);
            break;
        }

        final beforeLateRead = _state(h);

        gate.release();
        await checked;

        expect(_state(h), equals(beforeLateRead));
        expect(h.runtimeCallbacks, 0);

        final newLogin =
            transition == 'Account B Login' ||
            transition == 'fresh Account A Login';

        expect(h.session.acceptedProfilePhotoRevision, newLogin ? 2 : 1);

        if (transition == 'Account B Login') {
          expect(h.session.currentUser?.id, 202);
        }

        _expectHttpCounts(
          h,
          login: newLogin ? 2 : 1,
          me: newLogin ? 3 : 2,
          logout: transition == 'Logout' ? 1 : 0,
        );
      });
    }

    test(
      'validation errors and API diagnostics do not log fictional secrets',
      () async {
        final h = _Harness();
        await h.login();

        await _expectPrivateLogsAbsent(() async {
          h.meReplies.add(
            const _Reply(
              body: {
                'id': 101,
                'backend_debug': _private,
                'access': _accessA,
                'refresh': _refreshA,
              },
              expectedAccess: _accessA,
            ),
          );

          final malformed = await _captureApiFailure(h.read());

          expect(malformed.statusCode, 200);
          expect(malformed.fieldErrors, isEmpty);
          _expectNoSensitiveText(malformed.toString());

          h.meReplies.add(
            const _Reply(
              failure: DioExceptionType.connectionError,
              expectedAccess: _accessA,
            ),
          );

          final connection = await _captureApiFailure(h.read());

          expect(connection.statusCode, isNull);
          _expectNoSensitiveText(connection.toString());
        });

        expect(h.storage.clearCalls, 0);
        expect(h.session.acceptedProfilePhotoRevision, 1);

        _expectHttpCounts(h, me: 3);
      },
    );
  });
}
