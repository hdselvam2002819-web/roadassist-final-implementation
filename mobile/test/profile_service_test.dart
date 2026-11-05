import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/models/user_model.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

const _image = '/media/profile_images/fictional_avatar.png';
const _privateMarker = 'fictional-private-response-marker';

// Invalid fictional labels, never real JWTs.
const _access = 'profile-test-accepted-access';
const _refresh = 'profile-test-accepted-refresh';

const _watchdog = Duration(seconds: 5);

const _unexpectedMessage =
    'The server could not confirm the profile image change. '
    'The change may already have been saved. '
    'Please refresh your profile before trying again.';

Uint8List _bytes() {
  // Deliberately not an actual image. These tests exercise the client
  // contract, not Django/Pillow image-content validation.
  return Uint8List.fromList(utf8.encode('fictional-image-bytes'));
}

Map<String, dynamic> _user({Object? image = _image, String role = 'driver'}) {
  return {
    'id': 1,
    'username': 'fictional_profile_user',
    'email': 'profile@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': image,
  };
}

Map<String, dynamic> _body(Map<String, dynamic> user) {
  return {'message': _privateMarker, 'user': user};
}

void _expectUser(
  UserModel user, {
  required String? image,
  String role = 'driver',
}) {
  expect(user.id, 1);
  expect(user.username, 'fictional_profile_user');
  expect(user.email, 'profile@example.test');
  expect(user.role, role);
  expect(user.phoneNumber, '0000000000');
  expect(user.isEmailVerified, isTrue);
  expect(user.profileImage, image);
}

Matcher _malformedFailure(int? status) {
  return throwsA(
    isA<ApiException>()
        .having(
          (error) => error.userMessage,
          'safe message',
          _unexpectedMessage,
        )
        .having((error) => error.statusCode, 'status', status)
        .having((error) => error.fieldErrors, 'field errors', isEmpty)
        .having(
          (error) => error.toString(),
          'no raw response text',
          isNot(contains(_privateMarker)),
        ),
  );
}

Matcher _localImageFailure() {
  return throwsA(
    isA<ApiException>()
        .having((error) => error.statusCode, 'status', isNull)
        .having(
          (error) => error.firstErrorFor('profile_image'),
          'image validation error',
          isNotNull,
        ),
  );
}

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;

  bool denyOperations = false;
  int clearCalls = 0;
  final operations = <String>[];

  void _record(String operation) {
    operations.add(operation);

    if (denyOperations) {
      throw StateError('Profile service must not access credential storage.');
    }
  }

  @override
  Future<String?> readAccessToken() async {
    _record('read-access');
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    _record('read-refresh');
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    _record('read-marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    _record('write-marker');
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    _record('write-access');
    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    _record('write-refresh');
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    _record('clear');
    clearCalls++;
    access = null;
    refresh = null;
  }
}

class _Mutation {
  _Mutation(this.method, this.path, this.data);

  final String method;
  final String path;
  final Object? data;
}

class _SpyApiClient extends ApiClient {
  _SpyApiClient(super.storage, {required Dio dio}) : super(dio: dio);

  final mutations = <_Mutation>[];
  int getCalls = 0;
  int postCalls = 0;

  Object? responseBody = _body(_user());
  int? responseStatus = 200;
  Object? failure;

  Future<Response<dynamic>> _invoke(
    String method,
    String path,
    Object? data,
  ) async {
    mutations.add(_Mutation(method, path, data));

    final error = failure;

    if (error != null) {
      throw error;
    }

    return Response<dynamic>(
      requestOptions: RequestOptions(path: path, method: method),
      statusCode: responseStatus,
      data: responseBody,
    );
  }

  @override
  Future<Response<dynamic>> patch(String path, {Object? data}) {
    return _invoke('PATCH', path, data);
  }

  @override
  Future<Response<dynamic>> delete(String path, {Object? data}) {
    return _invoke('DELETE', path, data);
  }

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    getCalls++;
    throw StateError('Unexpected profile-service GET.');
  }

  @override
  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) async {
    getCalls++;
    throw StateError('Unexpected profile-service identity validation.');
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    postCalls++;
    throw StateError('Unexpected profile-service POST.');
  }
}

class _WireCall {
  _WireCall(RequestOptions options, this.bytes)
    : method = options.method.toUpperCase(),
      uri = options.uri,
      headers = Map<String, dynamic>.from(options.headers),
      data = options.data;

  final String method;
  final Uri uri;
  final Map<String, dynamic> headers;
  final Object? data;
  final Uint8List bytes;

  String? header(String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name.toLowerCase()) {
        return entry.value.toString();
      }
    }

    return null;
  }
}

class _WireAdapter implements HttpClientAdapter {
  final calls = <_WireCall>[];

  int status = 200;
  Object? body = _body(_user());
  DioExceptionType? failure;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final builder = BytesBuilder(copy: false);

    if (requestStream != null) {
      await for (final chunk in requestStream) {
        builder.add(chunk);
      }
    }

    calls.add(_WireCall(options, builder.takeBytes()));

    final transportFailure = failure;

    if (transportFailure != null) {
      throw DioException(requestOptions: options, type: transportFailure);
    }

    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _UnitHarness {
  _UnitHarness() {
    storage.denyOperations = true;

    dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl));
    dio.httpClientAdapter = adapter;

    api = _SpyApiClient(storage, dio: dio);
    service = ProfileService(api);

    addTearDown(() {
      try {
        expect(storage.operations, isEmpty);
        expect(adapter.calls, isEmpty);
        expect(api.getCalls, 0);
        expect(api.postCalls, 0);
      } finally {
        api.sessionTokens.dispose();
        dio.close(force: true);
      }
    });
  }

  final storage = _MemoryStorage();
  final adapter = _WireAdapter();

  late final Dio dio;
  late final _SpyApiClient api;
  late final ProfileService service;
}

class _TransportHarness {
  _TransportHarness({bool permissiveStatus = false}) {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        validateStatus: permissiveStatus ? (_) => true : null,
      ),
    );

    dio.httpClientAdapter = adapter;
    api = ApiClient(storage, dio: dio);
    service = ProfileService(api);

    api.setRuntimeRenewalCallback(({required int version}) async {
      renewalCalls++;
      throw StateError('A profile mutation must not trigger renewal.');
    });

    addTearDown(() {
      api.sessionTokens.dispose();
      dio.close(force: true);
    });
  }

  final storage = _MemoryStorage();
  final adapter = _WireAdapter();

  late final Dio dio;
  late final ApiClient api;
  late final ProfileService service;

  int renewalCalls = 0;

  Future<void> acceptFictionalSession() async {
    storage
      ..access = _access
      ..refresh = _refresh;

    final version = api.sessionTokens.beginLifecycle();

    // Fixture represents an already validated identity. No real JWT
    // verification or account authentication is claimed here.
    await api.sessionTokens
        .commitValidatedSession(
          version,
          const SessionTokenPair(
            accessToken: _access,
            refreshToken: _refresh,
            validatedUserId: 1,
          ),
        )
        .timeout(_watchdog);
  }
}

Future<UserModel> _mutate(ProfileService service, String method) {
  if (method == 'PATCH') {
    return service
        .uploadProfileImage(bytes: _bytes(), fileName: 'avatar.png')
        .timeout(_watchdog);
  }

  return service.removeProfileImage().timeout(_watchdog);
}

MultipartFile _singleUploadFile(_UnitHarness h) {
  final mutation = h.api.mutations.single;

  expect(mutation.method, 'PATCH');
  expect(mutation.path, ApiConfig.profileImageEndpoint);
  expect(mutation.data, isA<FormData>());

  final form = mutation.data! as FormData;

  expect(form.fields, isEmpty);
  expect(form.files, hasLength(1));
  expect(form.files.single.key, 'profile_image');

  return form.files.single.value;
}

Future<List<int>> _fileBytes(MultipartFile file) async {
  final chunks = await file.finalize().toList().timeout(_watchdog);
  return [for (final chunk in chunks) ...chunk];
}

typedef _BadBody = Object? Function(Map<String, dynamic> user);

Map<String, _BadBody> _malformedBodies() {
  final cases = <String, _BadBody>{
    'null body': (_) => null,
    'list body': (_) => <Object?>[],
    'string body': (_) => _privateMarker,
    'missing user': (_) => {'message': _privateMarker},
    'null user': (_) => {'user': null, 'message': _privateMarker},
    'list user': (_) => {'user': <Object?>[], 'message': _privateMarker},
  };

  final wrongTypes = <String, Object?>{
    'id': '1',
    'username': 7,
    'email': 7,
    'role': 7,
    'phone_number': 7,
    'is_email_verified': 'true',
    'profile_image': 7,
  };

  for (final entry in wrongTypes.entries) {
    final field = entry.key;

    cases['missing $field'] = (user) {
      user.remove(field);
      return _body(user);
    };

    cases['wrong type $field'] = (user) {
      return _body({...user, field: entry.value});
    };
  }

  for (final field in [
    'id',
    'username',
    'email',
    'role',
    'phone_number',
    'is_email_verified',
  ]) {
    cases['null $field'] = (user) => _body({...user, field: null});
  }

  cases['zero id'] = (user) => _body({...user, 'id': 0});
  cases['negative id'] = (user) => _body({...user, 'id': -1});
  cases['fractional id'] = (user) => _body({...user, 'id': 1.5});

  return cases;
}

void main() {
  group('ProfileService upload contract', () {
    for (final role in ['driver', 'provider']) {
      test('$role upload uses one PATCH and parses account fields', () async {
        final h = _UnitHarness();
        h.api.responseBody = _body(_user(role: role));
        final input = _bytes();

        final user = await h.service
            .uploadProfileImage(
              bytes: input,
              fileName: 'private-device-name.PNG',
            )
            .timeout(_watchdog);

        _expectUser(user, image: _image, role: role);
        expect(h.api.mutations, hasLength(1));

        final file = _singleUploadFile(h);
        expect(file.filename, 'profile_image.png');
        expect(file.contentType.toString(), 'image/png');
        expect(await _fileBytes(file), orderedEquals(input));
      });
    }

    final extensions = {
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'png': 'image/png',
      'webp': 'image/webp',
      'JPG': 'image/jpeg',
      'JPEG': 'image/jpeg',
      'PNG': 'image/png',
      'WEBP': 'image/webp',
    };

    for (final entry in extensions.entries) {
      test('accepts ${entry.key} extension', () async {
        final h = _UnitHarness();

        await h.service
            .uploadProfileImage(
              bytes: _bytes(),
              fileName: 'avatar.${entry.key}',
            )
            .timeout(_watchdog);

        final file = _singleUploadFile(h);
        expect(file.filename, 'profile_image.${entry.key.toLowerCase()}');
        expect(file.contentType.toString(), entry.value);
      });
    }

    test('empty bytes fail before dispatch', () async {
      final h = _UnitHarness();

      await expectLater(
        h.service.uploadProfileImage(
          bytes: Uint8List(0),
          fileName: 'avatar.png',
        ),
        _localImageFailure(),
      );

      expect(h.api.mutations, isEmpty);
    });

    test('more than 5 MiB fails before dispatch', () async {
      final h = _UnitHarness();

      await expectLater(
        h.service.uploadProfileImage(
          bytes: Uint8List(ProfileService.maxProfileImageBytes + 1),
          fileName: 'avatar.png',
        ),
        _localImageFailure(),
      );

      expect(h.api.mutations, isEmpty);
    });

    test('exactly 5 MiB passes preliminary size validation', () async {
      final h = _UnitHarness();

      await h.service
          .uploadProfileImage(
            bytes: Uint8List(ProfileService.maxProfileImageBytes),
            fileName: 'avatar.png',
          )
          .timeout(_watchdog);

      expect(_singleUploadFile(h).length, ProfileService.maxProfileImageBytes);
    });

    final badNames = {
      'empty': '',
      'no extension': 'avatar',
      'trailing dot': 'avatar.',
      'dot only': '.',
      'GIF': 'avatar.gif',
      'SVG': 'avatar.svg',
      'HEIC': 'avatar.heic',
      'executable suffix': 'avatar.png.exe',
      'NUL': 'avatar\u0000.png',
      'newline': 'avatar\n.png',
      'carriage return': 'avatar.png\r',
    };

    for (final entry in badNames.entries) {
      test('rejects filename: ${entry.key}', () async {
        final h = _UnitHarness();

        await expectLater(
          h.service.uploadProfileImage(bytes: _bytes(), fileName: entry.value),
          _localImageFailure(),
        );

        expect(h.api.mutations, isEmpty);
      });
    }

    test('each explicit upload creates fresh multipart objects', () async {
      final h = _UnitHarness();

      await _mutate(h.service, 'PATCH');
      await _mutate(h.service, 'PATCH');

      expect(h.api.mutations, hasLength(2));

      final first = h.api.mutations[0].data! as FormData;
      final second = h.api.mutations[1].data! as FormData;

      expect(identical(first, second), isFalse);
      expect(
        identical(first.files.single.value, second.files.single.value),
        isFalse,
      );
      expect(first.isFinalized, isFalse);
      expect(second.isFinalized, isFalse);

      expect(
        await _fileBytes(first.files.single.value),
        orderedEquals(_bytes()),
      );
      expect(
        await _fileBytes(second.files.single.value),
        orderedEquals(_bytes()),
      );
    });

    test(
      'caller byte mutation does not change captured upload bytes',
      () async {
        final h = _UnitHarness();
        final input = _bytes();
        final expected = List<int>.from(input);

        final operation = h.service.uploadProfileImage(
          bytes: input,
          fileName: 'avatar.png',
        );

        input.fillRange(0, input.length, 0);

        await operation.timeout(_watchdog);

        expect(await _fileBytes(_singleUploadFile(h)), orderedEquals(expected));
      },
    );
  });

  group('ProfileService removal', () {
    for (final message in [
      'Profile image removed successfully.',
      'No profile image is currently set.',
    ]) {
      test('accepts removal response: $message', () async {
        final h = _UnitHarness();
        h.api.responseBody = {'message': message, 'user': _user(image: null)};

        final user = await _mutate(h.service, 'DELETE');

        _expectUser(user, image: null);
        expect(h.api.mutations, hasLength(1));
        expect(h.api.mutations.single.method, 'DELETE');
        expect(h.api.mutations.single.path, ApiConfig.profileImageEndpoint);
        expect(h.api.mutations.single.data, isNull);
      });
    }
  });

  group('ProfileService response validation', () {
    for (final method in ['PATCH', 'DELETE']) {
      final validImage = method == 'PATCH' ? _image : null;

      for (final entry in _malformedBodies().entries) {
        test('$method safely rejects ${entry.key}', () async {
          final h = _UnitHarness();
          h.api.responseBody = entry.value(_user(image: validImage));

          await expectLater(_mutate(h.service, method), _malformedFailure(200));

          expect(h.api.mutations, hasLength(1));
        });
      }

      for (final status in <int?>[null, 201, 204]) {
        test('$method does not accept status $status', () async {
          final h = _UnitHarness();
          h.api
            ..responseStatus = status
            ..responseBody = _body(_user(image: validImage));

          await expectLater(
            _mutate(h.service, method),
            _malformedFailure(status),
          );

          expect(h.api.mutations, hasLength(1));
        });
      }

      test('$method does not require a backend display message', () async {
        final h = _UnitHarness();
        h.api.responseBody = {
          'user': _user(image: validImage),
          'unrelated': _privateMarker,
        };

        final user = await _mutate(h.service, method);
        _expectUser(user, image: validImage);
      });

      for (final status in <int?>[null, 400, 401, 403, 429, 500]) {
        test('$method preserves ApiException with status $status', () async {
          final h = _UnitHarness();
          final error = ApiException(
            'Fictional API failure.',
            statusCode: status,
            fieldErrors: const {
              'profile_image': ['Fictional image validation error.'],
            },
          );
          h.api.failure = error;

          await expectLater(_mutate(h.service, method), throwsA(same(error)));

          expect(h.api.mutations, hasLength(1));
          expect(
            error.firstErrorFor('profile_image'),
            'Fictional image validation error.',
          );
        });
      }

      test('$method preserves obsolete lifecycle errors', () async {
        final h = _UnitHarness();
        const error = ObsoleteSessionOperation();
        h.api.failure = error;

        await expectLater(_mutate(h.service, method), throwsA(same(error)));

        expect(h.api.mutations, hasLength(1));
      });
    }

    for (final entry in <String, Object?>{
      'null': null,
      'empty': '',
      'whitespace': '   ',
    }.entries) {
      test('upload rejects ${entry.key} returned image', () async {
        final h = _UnitHarness();
        h.api.responseBody = _body(_user(image: entry.value));

        await expectLater(_mutate(h.service, 'PATCH'), _malformedFailure(200));
      });
    }

    for (final image in [_image, '']) {
      test('removal rejects non-null returned image "$image"', () async {
        final h = _UnitHarness();
        h.api.responseBody = _body(_user(image: image));

        await expectLater(_mutate(h.service, 'DELETE'), _malformedFailure(200));
      });
    }
  });

  group('ProfileService image URL validation', () {
    final backend = Uri.parse(ApiConfig.baseUrl);
    final origin = backend.origin;

    final accepted = <String, String>{
      _image: 'fictional_avatar.png',
      '$origin$_image': 'fictional_avatar.png',
      '/media/profile_images/avatar%20name.jpg': 'avatar name.jpg',
      '/media/profile_images/caf%C3%A9.png': 'café.png',
      '/media/profile_images/avatar%2Dname.webp': 'avatar-name.webp',
      '/media/profile_images/avatar%2Ename.png': 'avatar.name.png',
    };

    for (final entry in accepted.entries) {
      test('accepts safe image URL ${entry.key}', () {
        final h = _UnitHarness();
        final result = h.service.resolveProfileImageUrl(entry.key);

        expect(result, isNotNull);
        final resolved = result!;

        expect(resolved.scheme, backend.scheme);
        expect(resolved.host, backend.host);
        expect(resolved.port, backend.port);
        expect(resolved.userInfo, isEmpty);
        expect(resolved.pathSegments.last, entry.value);
        expect(resolved.hasQuery, isFalse);
        expect(resolved.hasFragment, isFalse);
        expect(h.api.mutations, isEmpty);
      });
    }

    final rejectedPaths = [
      '/other/../media/profile_images/avatar.png',
      '/./media/profile_images/avatar.png',
      '/media/./profile_images/avatar.png',
      '/media/profile_images/../avatar.png',
      '/media/profile_images/./avatar.png',
      '/media/profile_images/sub/../avatar.png',
      '/media/profile_images/%2e',
      '/media/profile_images/%2e%2e',
      '/media/profile_images/%2E%2E/avatar.png',
      '/media/profile_images/..%2Favatar.png',
      '/media/profile_images/avatar%2fname.png',
      '/media/profile_images/avatar%5cname.png',
      '/media/profile_images/%252e%252e',
      '/media/profile_images/avatar%252fname.png',
      '/media/profile_images/avatar%255cname.png',
      '/media/profile_images/avatar%00.png',
      '/media/profile_images/avatar%0A.png',
      '/media/profile_images/avatar%.png',
      '/media/profile_images/avatar%FF.png',
      '/media/profile_images/',
      '/media/profile_images/sub/avatar.png',
      '/media/other/avatar.png',
      '/api/auth/me/',
      '/Media/profile_images/avatar.png',
    ];

    for (final path in rejectedPaths) {
      test('rejects original path before normalization: $path', () {
        final h = _UnitHarness();

        expect(h.service.resolveProfileImageUrl(path), isNull);

        // Preserve the original path text. Uri.resolve/replace here
        // could normalize the very traversal this test must exercise.
        expect(h.service.resolveProfileImageUrl('$origin$path'), isNull);
      });
    }

    final foreignHost = backend.host == 'outside.invalid'
        ? 'another.invalid'
        : 'outside.invalid';

    final rejectedUrls = <String, String?>{
      'null': null,
      'empty': '',
      'relative': 'media/profile_images/avatar.png',
      'dot relative': './media/profile_images/avatar.png',
      'parent relative': '../media/profile_images/avatar.png',
      'protocol relative': '//${backend.authority}$_image',
      'multiple leading slashes': '///media/profile_images/avatar.png',
      'foreign host': backend
          .replace(host: foreignHost, path: _image)
          .toString(),
      'changed port': backend
          .replace(
            port: backend.port == 65535 ? 65534 : backend.port + 1,
            path: _image,
          )
          .toString(),
      'changed scheme': backend
          .replace(
            scheme: backend.scheme == 'http' ? 'https' : 'http',
            port: backend.port,
            path: _image,
          )
          .toString(),
      'user information': backend
          .replace(userInfo: 'fictional-user', path: _image)
          .toString(),
      'file scheme': 'file:///media/profile_images/avatar.png',
      'data scheme': 'data:image/png;base64,fictional',
      'javascript scheme': 'javascript:fictional',
      'query': '$_image?size=small',
      'empty query': '$_image?',
      'fragment': '$_image#avatar',
      'empty fragment': '$_image#',
      'raw space': '/media/profile_images/avatar name.png',
      'raw newline': '/media/profile_images/avatar\n.png',
      'raw NUL': '/media/profile_images/avatar\u0000.png',
      'raw backslash': r'/media/profile_images/avatar\name.png',
      'encoded percent layer': '/media/profile_images/avatar%2520name.png',
    };

    for (final entry in rejectedUrls.entries) {
      test('rejects unsafe image URL: ${entry.key}', () {
        final h = _UnitHarness();

        expect(h.service.resolveProfileImageUrl(entry.value), isNull);
        expect(h.api.mutations, isEmpty);
      });
    }
  });

  group('ProfileService real ApiClient with fake transport', () {
    test(
      'serializes authenticated multipart with a matching boundary',
      () async {
        final h = _TransportHarness();
        await h.acceptFictionalSession();

        final user = await _mutate(h.service, 'PATCH');
        _expectUser(user, image: _image);

        expect(h.adapter.calls, hasLength(1));
        final call = h.adapter.calls.single;

        expect(call.method, 'PATCH');
        expect(
          call.uri,
          Uri.parse(ApiConfig.baseUrl).resolve(ApiConfig.profileImageEndpoint),
        );
        expect(call.header('authorization'), 'Bearer $_access');

        final contentType = call.header('content-type');
        expect(contentType, isNotNull);
        expect(contentType, startsWith('multipart/form-data;'));

        final match = RegExp(r'boundary=([^;]+)').firstMatch(contentType!);
        expect(match, isNotNull);
        final boundary = match!.group(1)!.trim().replaceAll('"', '');

        expect(boundary, isNotEmpty);

        final serialized = utf8.decode(call.bytes);

        expect(serialized, startsWith('--$boundary\r\n'));
        expect(serialized, endsWith('--$boundary--\r\n'));
        expect(
          serialized,
          contains('name="profile_image"; filename="profile_image.png"'),
        );
        expect(
          serialized.toLowerCase(),
          contains('content-type: image/png\r\n'),
        );
        expect(serialized, contains('\r\n\r\n${utf8.decode(_bytes())}\r\n'));
        expect(h.renewalCalls, 0);
      },
    );

    test('sends authenticated DELETE without a body', () async {
      final h = _TransportHarness();
      h.adapter.body = _body(_user(image: null));
      await h.acceptFictionalSession();

      _expectUser(await _mutate(h.service, 'DELETE'), image: null);

      expect(h.adapter.calls, hasLength(1));
      final call = h.adapter.calls.single;

      expect(call.method, 'DELETE');
      expect(call.uri.path, ApiConfig.profileImageEndpoint);
      expect(call.data, isNull);
      expect(call.bytes, isEmpty);
      expect(call.header('authorization'), 'Bearer $_access');
      expect(h.renewalCalls, 0);
    });

    for (final method in ['PATCH', 'DELETE']) {
      for (final permissive in [false, true]) {
        test('$method 401 is not renewed or replayed; '
            'permissiveStatus=$permissive', () async {
          final h = _TransportHarness(permissiveStatus: permissive);
          h.adapter
            ..status = 401
            ..body = {'detail': 'Fictional expired access.'};

          await h.acceptFictionalSession();

          final version = h.api.sessionTokens.version;
          final revision =
              h.api.sessionTokens.activeCredentialSnapshot!.revision;
          final accepted = h.api.sessionTokens.activeTokens;
          final storageOperations = List<String>.from(h.storage.operations);

          await expectLater(
            _mutate(h.service, method),
            throwsA(
              isA<ApiException>().having(
                (error) => error.statusCode,
                'status',
                401,
              ),
            ),
          );

          expect(h.adapter.calls, hasLength(1));
          expect(h.adapter.calls.single.method, method);
          expect(
            h.adapter.calls.single.uri.path,
            ApiConfig.profileImageEndpoint,
          );
          expect(h.renewalCalls, 0);
          expect(h.api.sessionTokens.version, version);
          expect(
            h.api.sessionTokens.activeCredentialSnapshot!.revision,
            revision,
          );
          expect(h.api.sessionTokens.activeTokens, same(accepted));
          expect(h.storage.operations, orderedEquals(storageOperations));
          expect(h.storage.clearCalls, 0);
          expect(h.storage.access, _access);
          expect(h.storage.refresh, _refresh);
          expect(h.storage.marker, isFalse);
        });
      }
    }

    test(
      'preserves backend image field errors through the real client',
      () async {
        final h = _TransportHarness();
        h.adapter
          ..status = 400
          ..body = {
            'profile_image': ['Fictional invalid image.'],
          };

        await h.acceptFictionalSession();

        await expectLater(
          _mutate(h.service, 'PATCH'),
          throwsA(
            isA<ApiException>()
                .having((error) => error.statusCode, 'status', 400)
                .having(
                  (error) => error.firstErrorFor('profile_image'),
                  'image error',
                  'Fictional invalid image.',
                ),
          ),
        );

        expect(h.adapter.calls, hasLength(1));
        expect(h.renewalCalls, 0);
      },
    );

    for (final method in ['PATCH', 'DELETE']) {
      for (final failure in [
        DioExceptionType.connectionError,
        DioExceptionType.receiveTimeout,
      ]) {
        test(
          '$method ${failure.name} does not retry or delete credentials',
          () async {
            final h = _TransportHarness();
            h.adapter.failure = failure;

            await h.acceptFictionalSession();
            final storageOperations = List<String>.from(h.storage.operations);

            await expectLater(
              _mutate(h.service, method),
              throwsA(
                isA<ApiException>().having(
                  (error) => error.statusCode,
                  'status',
                  isNull,
                ),
              ),
            );

            expect(h.adapter.calls, hasLength(1));
            expect(h.renewalCalls, 0);
            expect(h.storage.operations, orderedEquals(storageOperations));
            expect(h.storage.clearCalls, 0);
            expect(h.storage.access, _access);
            expect(h.storage.refresh, _refresh);
          },
        );
      }
    }
  });
}
