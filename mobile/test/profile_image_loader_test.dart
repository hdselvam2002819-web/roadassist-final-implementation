import 'dart:async';
import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/profile_image_loader.dart';
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

const _url = '/media/profile_images/fictional_loader_photo.png';
const _secret = 'fictional-private-marker-not-a-real-credential';
const _limit = Duration(seconds: 5);
const _controlledOverall = Duration(seconds: 2);

Uri get _absoluteUrl => Uri.parse(ApiConfig.baseUrl).resolve(_url);

final _crcTable = List<int>.generate(256, (value) {
  var crc = value;
  for (var bit = 0; bit < 8; bit++) {
    crc = (crc & 1) != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1;
  }
  return crc;
});

Uint8List _uint32(int value) {
  final data = ByteData(4)..setUint32(0, value);
  return data.buffer.asUint8List();
}

int _crc32(List<int> type, List<int> data) {
  var crc = 0xFFFFFFFF;

  for (final byte in type) {
    crc = _crcTable[(crc ^ byte) & 0xFF] ^ (crc >> 8);
  }
  for (final byte in data) {
    crc = _crcTable[(crc ^ byte) & 0xFF] ^ (crc >> 8);
  }

  return crc ^ 0xFFFFFFFF;
}

void _pngChunk(BytesBuilder output, String type, List<int> data) {
  final typeBytes = ascii.encode(type);
  output
    ..add(_uint32(data.length))
    ..add(typeBytes)
    ..add(data)
    ..add(_uint32(_crc32(typeBytes, data)));
}

/// Constructs a one-pixel RGBA PNG with valid chunk framing and CRCs.
///
/// Padding uses an ancillary/private PNG chunk, not arbitrary bytes
/// appended to a filename or signature.
Uint8List _png({int? targetSize}) {
  const signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  final ihdr = ByteData(13)
    ..setUint32(0, 1)
    ..setUint32(4, 1)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  final header = ihdr.buffer.asUint8List();
  final compressed = ZLibEncoder().convert([0, 0x40, 0x80, 0xA0, 0xFF]);

  Uint8List build(int? padding) {
    final output = BytesBuilder(copy: false)..add(signature);
    _pngChunk(output, 'IHDR', header);
    if (padding != null) {
      _pngChunk(output, 'raNd', Uint8List(padding));
    }
    _pngChunk(output, 'IDAT', compressed);
    _pngChunk(output, 'IEND', const []);
    return output.takeBytes();
  }

  final base = build(null);
  if (targetSize == null) {
    return base;
  }

  final padding = targetSize - base.length - 12;
  if (padding < 0) {
    throw ArgumentError('Requested PNG fixture is too small.');
  }

  final result = build(padding);
  if (result.length != targetSize) {
    throw StateError('PNG fixture size was incorrect.');
  }
  return result;
}

/// Minimal baseline grayscale JPEG: quantization/Huffman tables,
/// one frame, one scan, one zero-coefficient block and EOI.
Uint8List _jpeg() {
  final output = BytesBuilder(copy: false)..add(const [0xFF, 0xD8]);

  void segment(int marker, List<int> payload) {
    final length = payload.length + 2;
    output.add([0xFF, marker, length >> 8, length & 0xFF, ...payload]);
  }

  segment(0xDB, [0, ...List<int>.filled(64, 1)]);
  segment(0xC0, const [8, 0, 1, 0, 1, 1, 1, 0x11, 0]);

  final counts = [1, ...List<int>.filled(15, 0)];
  segment(0xC4, [0x00, ...counts, 0x00, 0x10, ...counts, 0x00]);

  segment(0xDA, const [1, 1, 0, 0, 63, 0]);
  output.add(const [0x3F, 0xFF, 0xD9]);
  return output.takeBytes();
}

Uint8List _webp() {
  return base64Decode(
    'UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA',
  );
}

Map<String, List<String>> _headers(int length, {String mime = 'image/png'}) {
  return {
    'content-type': [mime],
    'content-length': ['$length'],
  };
}

Future<void> _observe(Future<dynamic> work) {
  return work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
}

Future<ProfileImageLoadException> _failure(
  Future<Uint8List?> work,
  ProfileImageLoadFailure category, {
  int? status,
}) {
  return work.then<ProfileImageLoadException>(
    (_) => fail('Expected a sanitized image-loader failure.'),
    onError: (Object error, StackTrace _) {
      expect(error, isA<ProfileImageLoadException>());
      expect(error, isNot(isA<DioException>()));

      final result = error as ProfileImageLoadException;
      expect(result.category, category);
      expect(result.statusCode, status);

      final publicText = '${result.userMessage}\n$result';
      expect(publicText, isNot(contains(_secret)));
      expect(publicText, isNot(contains(_absoluteUrl.toString())));
      expect(publicText, isNot(contains('RequestOptions')));

      return result;
    },
  );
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

class _DeniedStorage extends TokenStorageService {
  final operations = <String>[];

  Future<T> _reject<T>(String operation) async {
    operations.add(operation);
    throw StateError('Unexpected credential-storage access.');
  }

  @override
  Future<String?> readAccessToken() => _reject('read-access');

  @override
  Future<String?> readRefreshToken() => _reject('read-refresh');

  @override
  Future<bool> readRestorationSuppressed() => _reject('read-marker');

  @override
  Future<void> saveAccessToken(String token) => _reject('write-access');

  @override
  Future<void> saveRefreshToken(String token) => _reject('write-refresh');

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) =>
      _reject('write-marker');

  @override
  Future<void> clearTokens() => _reject('clear');
}

class _DeniedAdapter implements HttpClientAdapter {
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    throw StateError('Authenticated API transport must not be used.');
  }

  @override
  void close({bool force = false}) {}
}

/// A real single-subscription controller with observable subscription
/// operations. It does not fabricate production-private state.
class _ProbeStream extends Stream<Uint8List> {
  _ProbeStream({this.automaticBytes, bool sync = false}) {
    _controller = StreamController<Uint8List>(
      sync: sync,
      onListen: () {
        final bytes = automaticBytes;
        if (bytes != null) {
          scheduleMicrotask(() {
            if (_subscription?.cancelled ?? true) {
              return;
            }
            add(bytes);
            end();
          });
        }
      },
    );
  }

  final Uint8List? automaticBytes;
  late final StreamController<Uint8List> _controller;
  _ProbeSubscription? _subscription;

  final listened = Completer<void>();
  final firstChunkDelivered = Completer<void>();
  final paused = Completer<void>();
  final resumed = Completer<void>();
  final cancelled = Completer<void>();

  final events = <String>[];
  int listenCount = 0;
  int producedChunks = 0;
  int deliveredChunks = 0;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int resumeAfterCancel = 0;

  void Function()? onPauseOnce;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listenCount++;

    final inner = _controller.stream.listen(
      (chunk) {
        deliveredChunks++;
        onData?.call(chunk);

        if (!firstChunkDelivered.isCompleted) {
          firstChunkDelivered.complete();
        }
      },
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );

    final result = _ProbeSubscription(this, inner);
    _subscription = result;

    if (!listened.isCompleted) {
      listened.complete();
    }

    return result;
  }

  void add(Uint8List bytes) {
    if (!_controller.isClosed) {
      producedChunks++;
      _controller.add(bytes);
    }
  }

  void end() {
    if (!_controller.isClosed) {
      unawaited(_observe(_controller.close()));
    }
  }

  void dispose() {
    final subscription = _subscription;
    if (subscription != null) {
      unawaited(_observe(subscription.cancel()));
    }
    end();
  }
}

class _ProbeSubscription implements StreamSubscription<Uint8List> {
  _ProbeSubscription(this.probe, this.inner);

  final _ProbeStream probe;
  final StreamSubscription<Uint8List> inner;

  bool cancelled = false;
  Future<void>? _cancelFuture;

  @override
  Future<void> cancel() {
    final existing = _cancelFuture;
    if (existing != null) {
      return existing;
    }

    cancelled = true;
    probe.events.add('cancel');

    final result = inner.cancel().whenComplete(() {
      if (!probe.cancelled.isCompleted) {
        probe.cancelled.complete();
      }
    });

    _cancelFuture = result;
    return result;
  }

  @override
  void pause([Future<void>? resumeSignal]) {
    if (cancelled) {
      return;
    }

    probe.pauseCalls++;
    probe.events.add('pause');
    inner.pause(resumeSignal);

    final action = probe.onPauseOnce;
    probe.onPauseOnce = null;
    action?.call();

    if (!probe.paused.isCompleted) {
      probe.paused.complete();
    }
  }

  @override
  void resume() {
    if (cancelled) {
      probe.resumeAfterCancel++;
      return;
    }

    probe.resumeCalls++;
    probe.events.add('resume');
    inner.resume();

    if (!probe.resumed.isCompleted) {
      probe.resumed.complete();
    }
  }

  @override
  bool get isPaused => !cancelled && inner.isPaused;

  @override
  void onData(void Function(Uint8List data)? handleData) {
    inner.onData(handleData);
  }

  @override
  void onError(Function? handleError) {
    inner.onError(handleError);
  }

  @override
  void onDone(void Function()? handleDone) {
    inner.onDone(handleDone);
  }

  @override
  Future<E> asFuture<E>([E? futureValue]) {
    return inner.asFuture<E>(futureValue);
  }
}

class _Plan {
  _Plan({
    required this.body,
    required this.headers,
    this.status = 200,
    this.headerGate,
    this.transportFailure,
    this.rawFailure,
    this.isRedirect = false,
  });

  final _ProbeStream body;
  final Map<String, List<String>> headers;
  final int status;
  final _Gate? headerGate;
  final DioExceptionType? transportFailure;
  final Object? rawFailure;
  final bool isRedirect;
}

class _Call {
  _Call(RequestOptions options, this.hasRequestStream)
    : method = options.method,
      uri = options.uri,
      headers = Map<String, dynamic>.from(options.headers),
      data = options.data,
      followRedirects = options.followRedirects,
      maxRedirects = options.maxRedirects,
      connectTimeout = options.connectTimeout,
      receiveTimeout = options.receiveTimeout,
      responseType = options.responseType,
      receiveDataWhenStatusError = options.receiveDataWhenStatusError,
      transportToken = options.cancelToken;

  final String method;
  final Uri uri;
  final Map<String, dynamic> headers;
  final Object? data;
  final bool hasRequestStream;
  final bool followRedirects;
  final int maxRedirects;
  final Duration? connectTimeout;
  final Duration? receiveTimeout;
  final ResponseType responseType;
  final bool receiveDataWhenStatusError;
  final CancelToken? transportToken;

  final cancelled = Completer<void>();
  final finished = Completer<void>();

  String? header(String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name.toLowerCase()) {
        return entry.value.toString();
      }
    }
    return null;
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.nextPlan);

  final _Plan Function() nextPlan;
  final calls = <_Call>[];
  int closeCalls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final call = _Call(options, requestStream != null);
    calls.add(call);

    if (cancelFuture != null) {
      unawaited(
        cancelFuture.then<void>((_) {
          if (!call.cancelled.isCompleted) {
            call.cancelled.complete();
          }
        }),
      );
    }

    final plan = nextPlan();

    try {
      if (plan.headerGate != null) {
        await plan.headerGate!.pause();
      }

      if (plan.rawFailure != null) {
        throw plan.rawFailure!;
      }

      if (plan.transportFailure != null) {
        throw DioException(
          requestOptions: options,
          type: plan.transportFailure!,
          message: _secret,
          error: StateError(_secret),
        );
      }

      // Deliberately permits late completion after cancellation so the
      // loader's late-response cleanup is exercised.
      return ResponseBody(
        plan.body,
        plan.status,
        headers: plan.headers,
        isRedirect: plan.isRedirect,
      );
    } finally {
      call.finished.complete();
    }
  }

  @override
  void close({bool force = false}) {
    closeCalls++;
  }
}

class _Fixture {
  _Fixture({
    Duration overallTimeout = ProfileImageLoader.defaultOverallTimeout,
    Duration receiveTimeout = ProfileImageLoader.defaultReceiveTimeout,
    ProfileImageUrlResolver? resolver,
  }) {
    apiDio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        headers: const {
          'Authorization': 'Bearer $_secret',
          'Cookie': 'fictional=$_secret',
        },
      ),
    );
    apiDio.httpClientAdapter = deniedAdapter;
    api = ApiClient(storage, dio: apiDio);
    profile = ProfileService(api);

    adapter = _Adapter(() {
      return plans.isEmpty ? makePlan() : plans.removeAt(0);
    });

    loader = ProfileImageLoader(
      resolveUrl: resolver ?? profile.resolveProfileImageUrl,
      adapter: adapter,
      overallTimeout: overallTimeout,
      receiveTimeout: receiveTimeout,
    );

    addTearDown(close);
  }

  final storage = _DeniedStorage();
  final deniedAdapter = _DeniedAdapter();
  final plans = <_Plan>[];
  final probes = <_ProbeStream>[];
  final gates = <_Gate>[];
  final _settled = <Future<void>>[];

  late final Dio apiDio;
  late final ApiClient api;
  late final ProfileService profile;
  late final _Adapter adapter;
  late final ProfileImageLoader loader;

  bool _closed = false;

  _Gate gate() {
    final result = _Gate();
    gates.add(result);
    return result;
  }

  _Plan makePlan({
    Uint8List? bytes,
    bool controlled = false,
    bool sync = false,
    String mime = 'image/png',
    Map<String, List<String>>? headers,
    int status = 200,
    _Gate? headerGate,
    DioExceptionType? transportFailure,
    Object? rawFailure,
    bool isRedirect = false,
  }) {
    final content = bytes ?? _png();
    final body = _ProbeStream(
      automaticBytes: controlled ? null : content,
      sync: sync,
    );
    probes.add(body);

    return _Plan(
      body: body,
      headers:
          headers ??
          (controlled
              ? {
                  'content-type': [mime],
                }
              : _headers(content.length, mime: mime)),
      status: status,
      headerGate: headerGate,
      transportFailure: transportFailure,
      rawFailure: rawFailure,
      isRedirect: isRedirect,
    );
  }

  Future<Uint8List?> load({String? url = _url, CancelToken? token}) {
    final work = loader.load(url, cancelToken: token).timeout(_limit);
    _settled.add(_observe(work));
    return work;
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    loader.dispose();

    for (final gate in gates) {
      gate.release();
    }
    for (final probe in probes) {
      probe.dispose();
    }

    try {
      await Future.wait<void>(_settled).timeout(_limit);
      await Future.wait<void>(adapter.calls.map((call) => call.finished.future))
          .timeout(_limit);

      expect(storage.operations, isEmpty);
      expect(deniedAdapter.calls, 0);
      expect(api.sessionTokens.version, 0);
      expect(api.sessionTokens.activeTokens, isNull);
    } finally {
      api.sessionTokens.dispose();
      apiDio.close(force: true);
    }
  }
}

/// Controls only the selected Timer duration. Other timers, including
/// Dio's event-queue work and the test watchdog, run normally.
class _Clock {
  _Clock(this.duration);

  final Duration duration;
  final timers = <_ControlledTimer>[];

  Future<void> run(Future<void> Function() body) {
    return runZoned<Future<void>>(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          if (delay == duration) {
            final timer = _ControlledTimer(zone, callback);
            timers.add(timer);
            return timer;
          }
          return parent.createTimer(zone, delay, callback);
        },
      ),
    );
  }

  void fireActive() {
    final active = timers.where((timer) => timer.isActive).toList();
    expect(active, hasLength(1));
    active.single.fire();
  }

  void cancelAll() {
    for (final timer in timers) {
      timer.cancel();
    }
  }

  void expectInactive() {
    expect(timers.where((timer) => timer.isActive), isEmpty);
  }
}

class _ControlledTimer implements Timer {
  _ControlledTimer(this.zone, this.callback);

  final Zone zone;
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  void fire() {
    if (_active) {
      _active = false;
      _tick++;
      zone.runGuarded(callback);
    }
  }

  @override
  void cancel() {
    _active = false;
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;
}

void _expectCancelledSource(_ProbeStream probe) {
  expect(probe.events, contains('cancel'));
  expect(probe.resumeAfterCancel, 0);

  final cancellation = probe.events.indexOf('cancel');
  expect(probe.events.skip(cancellation + 1), isNot(contains('resume')));
}

void main() {
  group('URL boundary and credential privacy', () {
    for (final input in <String?>[
      null,
      '',
      'media/profile_images/photo.png',
      '../media/profile_images/photo.png',
      '/other/../media/profile_images/photo.png',
      '/media/profile_images/../photo.png',
      '/media/profile_images/%2e%2e/photo.png',
      '/media/profile_images/a%2fb.png',
      '/media/profile_images/a%252fb.png',
      '/media/profile_images/a%5cb.png',
      '/media/profile_images/a.png?secret=value',
      '/media/profile_images/a.png#fragment',
      '//foreign.invalid/media/profile_images/a.png',
      'https://foreign.invalid/media/profile_images/a.png',
      'file:///media/profile_images/a.png',
      'data:image/png;base64,AAAA',
      '/media/profile_images/a\n.png',
    ]) {
      test('rejected URL produces no request: ${input ?? "null"}', () async {
        final h = _Fixture();

        expect(await h.load(url: input), isNull);
        expect(h.adapter.calls, isEmpty);
      });
    }

    for (final absolute in [false, true]) {
      test(
        'valid ${absolute ? 'absolute' : 'relative'} URL uses one private GET',
        () async {
          final h = _Fixture();
          final bytes = _png();
          h.plans.add(h.makePlan(bytes: bytes));

          expect(
            await h.load(url: absolute ? _absoluteUrl.toString() : _url),
            orderedEquals(bytes),
          );

          expect(h.adapter.calls, hasLength(1));
          final call = h.adapter.calls.single;

          expect(call.method, 'GET');
          expect(call.uri, _absoluteUrl);
          expect(call.data, isNull);
          expect(call.hasRequestStream, isFalse);
          expect(call.followRedirects, isFalse);
          expect(call.maxRedirects, 0);
          expect(call.responseType, ResponseType.stream);
          expect(call.receiveDataWhenStatusError, isFalse);
          expect(call.connectTimeout, const Duration(seconds: 5));
          expect(call.receiveTimeout, const Duration(seconds: 10));
          expect(call.header('Accept-Encoding'), 'identity');

          for (final header in [
            'Authorization',
            'Cookie',
            'Proxy-Authorization',
          ]) {
            expect(call.header(header), isNull);
          }
        },
      );
    }

    test(
      'origin defense rejects a foreign result from an injected resolver',
      () async {
        final h = _Fixture(
          resolver: (_) =>
              Uri.parse('https://foreign.invalid/media/profile_images/a.png'),
        );

        expect(await h.load(), isNull);
        expect(h.adapter.calls, isEmpty);
      },
    );

    test('resolver exception is sanitized without dispatch', () async {
      final h = _Fixture(resolver: (_) => throw StateError(_secret));

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
      expect(h.adapter.calls, isEmpty);
    });
  });

  group('HTTP status and body rejection', () {
    for (final status in [
      301,
      302,
      303,
      307,
      308,
      204,
      206,
      304,
      400,
      401,
      403,
      404,
      429,
      500,
    ]) {
      test(
        'HTTP $status is rejected without reading body or retrying',
        () async {
          final h = _Fixture();
          final plan = h.makePlan(
            status: status,
            bytes: Uint8List.fromList(utf8.encode(_secret)),
            headers: {
              'content-type': ['text/html'],
              'location': ['https://foreign.invalid/$_secret'],
            },
          );
          h.plans.add(plan);

          await _failure(
            h.load(),
            ProfileImageLoadFailure.httpRejected,
            status: status,
          );
          await plan.body.cancelled.future.timeout(_limit);

          expect(h.adapter.calls, hasLength(1));
          expect(plan.body.producedChunks, 0);
          expect(plan.body.deliveredChunks, 0);
        },
      );
    }

    test('redirect metadata is rejected even with status 200', () async {
      final h = _Fixture();
      final plan = h.makePlan(isRedirect: true);
      h.plans.add(plan);

      await _failure(
        h.load(),
        ProfileImageLoadFailure.httpRejected,
        status: 200,
      );
      expect(h.adapter.calls, hasLength(1));
    });
  });

  group('Raw header validation', () {
    for (final name in ['content-type', 'content-length', 'content-encoding']) {
      for (final differentlyCased in [false, true]) {
        test(
          '$name duplicate ${differentlyCased ? 'keys' : 'values'} rejected',
          () async {
            final h = _Fixture();
            final bytes = _png();
            final headers = _headers(bytes.length)
              ..['content-encoding'] = ['identity'];
            final value = headers[name]!.single;

            if (differentlyCased) {
              headers[name.toUpperCase()] = [value];
            } else {
              headers[name] = [value, value];
            }

            final plan = h.makePlan(bytes: bytes, headers: headers);
            h.plans.add(plan);

            await _failure(
              h.load(),
              ProfileImageLoadFailure.invalidImage,
              status: 200,
            );
            await plan.body.cancelled.future.timeout(_limit);
            expect(plan.body.deliveredChunks, 0);
          },
        );
      }
    }

    for (final mime in <String?>[
      null,
      '',
      'not-a-mime',
      'text/html',
      'application/json',
      'image/gif',
      'image/svg+xml',
      'application/octet-stream',
      'image/png\r\n$_secret',
    ]) {
      test('missing/malformed/unsupported MIME rejected: $mime', () async {
        final h = _Fixture();
        final headers = <String, List<String>>{
          if (mime != null) 'content-type': [mime],
        };
        h.plans.add(h.makePlan(headers: headers));

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }

    test('MIME case and ordinary parameters are accepted', () async {
      final h = _Fixture();
      final bytes = _png();

      h.plans.add(
        h.makePlan(
          bytes: bytes,
          headers: {
            'Content-Type': ['IMAGE/PNG; charset="binary"'],
            'Content-Length': [' ${bytes.length} '],
            'Content-Encoding': ['Identity'],
          },
        ),
      );

      expect(await h.load(), orderedEquals(bytes));
    });

    for (final encoding in ['', 'gzip', 'br', 'identity, gzip']) {
      test('unsupported encoding rejected: "$encoding"', () async {
        final h = _Fixture();
        final bytes = _png();
        h.plans.add(
          h.makePlan(
            bytes: bytes,
            headers: {
              ..._headers(bytes.length),
              'content-encoding': [encoding],
            },
          ),
        );

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }

    for (final name in ['content-type', 'content-length', 'content-encoding']) {
      test('explicitly empty $name header list rejected', () async {
        final h = _Fixture();
        final bytes = _png();

        h.plans.add(
          h.makePlan(
            bytes: bytes,
            headers: {..._headers(bytes.length), name: <String>[]},
          ),
        );

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }
  });

  group('Download cap and HTTP length integrity', () {
    test('missing Content-Length succeeds with bounded stream', () async {
      final h = _Fixture();
      final bytes = _png();
      h.plans.add(
        h.makePlan(
          bytes: bytes,
          headers: {
            'content-type': ['image/png'],
          },
        ),
      );

      expect(await h.load(), orderedEquals(bytes));
    });

    test('a correctly framed PNG at exactly 5 MiB succeeds', () async {
      final h = _Fixture();
      final bytes = _png(targetSize: ProfileImageLoader.maxImageBytes);
      final plan = h.makePlan(
        controlled: true,
        headers: _headers(bytes.length),
      );
      h.plans.add(plan);

      final result = h.load();
      await plan.body.listened.future.timeout(_limit);

      // Controlled production in multiple chunks, not one opaque blob.
      for (var offset = 0; offset < bytes.length; offset += 64 * 1024) {
        final end = offset + 64 * 1024 < bytes.length
            ? offset + 64 * 1024
            : bytes.length;
        plan.body.add(Uint8List.sublistView(bytes, offset, end));
      }
      plan.body.end();

      final loaded = await result;
      expect(loaded, orderedEquals(bytes));
      expect(loaded!.length, ProfileImageLoader.maxImageBytes);
    });

    test('oversized declared length is rejected before collection', () async {
      final h = _Fixture();
      final plan = h.makePlan(
        headers: _headers(ProfileImageLoader.maxImageBytes + 1),
      );
      h.plans.add(plan);

      await _failure(h.load(), ProfileImageLoadFailure.tooLarge, status: 200);
      await plan.body.cancelled.future.timeout(_limit);

      expect(plan.body.producedChunks, 0);
      expect(plan.body.deliveredChunks, 0);
    });

    for (final overflow in [1, 4096]) {
      test('streaming cap rejects $overflow excess bytes', () async {
        final h = _Fixture();
        final plan = h.makePlan(controlled: true);
        h.plans.add(plan);

        final checked = _failure(
          h.load(),
          ProfileImageLoadFailure.tooLarge,
          status: 200,
        );
        await plan.body.listened.future.timeout(_limit);

        plan.body.add(Uint8List(ProfileImageLoader.maxImageBytes));
        plan.body.add(Uint8List(overflow));

        await checked;
        await plan.body.cancelled.future.timeout(_limit);

        final delivered = plan.body.deliveredChunks;
        plan.body.add(Uint8List(1));
        expect(plan.body.deliveredChunks, delivered);
        _expectCancelledSource(plan.body);
      });
    }

    for (final difference in [-1, 1]) {
      test(
        'declared length ${difference < 0 ? 'too small' : 'too large'} rejected',
        () async {
          final h = _Fixture();
          final bytes = _png();
          h.plans.add(
            h.makePlan(
              bytes: bytes,
              headers: _headers(bytes.length + difference),
            ),
          );

          await _failure(
            h.load(),
            ProfileImageLoadFailure.invalidImage,
            status: 200,
          );
        },
      );
    }

    for (final value in [
      '0',
      '-1',
      '',
      'abc',
      '+20',
      '1.5',
      '20, 20',
      '20\n',
      '99999999999999999999999999999999999999999999',
    ]) {
      test('invalid length "$value" rejected', () async {
        final h = _Fixture();
        h.plans.add(
          h.makePlan(
            headers: {
              'content-type': ['image/png'],
              'content-length': [value],
            },
          ),
        );

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }

    test('empty body without a length is rejected', () async {
      final h = _Fixture();
      h.plans.add(
        h.makePlan(
          bytes: Uint8List(0),
          headers: {
            'content-type': ['image/png'],
          },
        ),
      );

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });
  });

  group('Basic image-format validation', () {
    final fixtures = <String, Uint8List Function()>{
      'image/jpeg': _jpeg,
      'image/png': _png,
      'image/webp': _webp,
    };

    for (final entry in fixtures.entries) {
      test('${entry.key} fixture succeeds', () async {
        final h = _Fixture();
        final bytes = entry.value();
        h.plans.add(h.makePlan(bytes: bytes, mime: entry.key));

        expect(await h.load(), orderedEquals(bytes));
      });
    }

    test(
      'JPEG trailing bytes are not rejected solely for following EOI',
      () async {
        final h = _Fixture();
        final bytes = Uint8List.fromList([..._jpeg(), 0, 0, 0, 0x20]);
        h.plans.add(h.makePlan(bytes: bytes, mime: 'image/jpeg'));

        expect(await h.load(), orderedEquals(bytes));
      },
    );

    for (final mime in ['image/jpeg', 'image/webp']) {
      test('PNG bytes declared as $mime are rejected', () async {
        final h = _Fixture();
        h.plans.add(h.makePlan(bytes: _png(), mime: mime));

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }

    for (final text in [
      'GIF89a$_secret',
      '<svg>$_secret</svg>',
      '{"private":"$_secret"}',
      '<html>$_secret</html>',
    ]) {
      test('non-image payload cannot pass image/png MIME', () async {
        final h = _Fixture();
        h.plans.add(h.makePlan(bytes: Uint8List.fromList(utf8.encode(text))));

        await _failure(
          h.load(),
          ProfileImageLoadFailure.invalidImage,
          status: 200,
        );
      });
    }

    test('truncated PNG header rejected', () async {
      final h = _Fixture();
      h.plans.add(h.makePlan(bytes: Uint8List.sublistView(_png(), 0, 20)));

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });

    test('zero PNG width rejected', () async {
      final h = _Fixture();
      final bytes = _png();
      ByteData.sublistView(bytes).setUint32(16, 0);
      h.plans.add(h.makePlan(bytes: bytes));

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });

    test('JPEG impossible first segment length rejected', () async {
      final h = _Fixture();
      h.plans.add(
        h.makePlan(
          bytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0]),
          mime: 'image/jpeg',
        ),
      );

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });

    test('short WebP payload rejected without a bounds exception', () async {
      final h = _Fixture();
      final bytes = Uint8List(20)
        ..setAll(0, ascii.encode('RIFF'))
        ..setAll(8, ascii.encode('WEBP'))
        ..setAll(12, ascii.encode('VP8L'));
      ByteData.sublistView(bytes)
        ..setUint32(4, 12, Endian.little)
        ..setUint32(16, 5, Endian.little);

      h.plans.add(h.makePlan(bytes: bytes, mime: 'image/webp'));

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });

    test('incorrect WebP RIFF length rejected', () async {
      final h = _Fixture();
      final bytes = _webp();
      ByteData.sublistView(bytes).setUint32(4, 1, Endian.little);
      h.plans.add(h.makePlan(bytes: bytes, mime: 'image/webp'));

      await _failure(
        h.load(),
        ProfileImageLoadFailure.invalidImage,
        status: 200,
      );
    });
  });

  group('Cancellation and backpressure', () {
    test(
      'pre-cancelled token prevents dispatch and hides caller reason',
      () async {
        final h = _Fixture();
        final token = CancelToken()..cancel(_secret);

        await _failure(h.load(token: token), ProfileImageLoadFailure.cancelled);
        expect(h.adapter.calls, isEmpty);
      },
    );

    test('cancellation before headers rejects a late adapter result', () async {
      final h = _Fixture();
      final gate = h.gate();
      final plan = h.makePlan(headerGate: gate);
      final token = CancelToken();
      h.plans.add(plan);

      final checked = _failure(
        h.load(token: token),
        ProfileImageLoadFailure.cancelled,
      );
      await gate.reached;

      token.cancel(_secret);
      await checked;
      await h.adapter.calls.single.cancelled.future.timeout(_limit);

      expect(plan.body.listenCount, 0);

      gate.release();
      await plan.body.cancelled.future.timeout(_limit);

      expect(plan.body.deliveredChunks, 0);
      expect(h.adapter.calls, hasLength(1));
    });

    test('cancellation after headers cancels a waiting body', () async {
      final h = _Fixture();
      final plan = h.makePlan(controlled: true);
      final token = CancelToken();
      h.plans.add(plan);

      final checked = _failure(
        h.load(token: token),
        ProfileImageLoadFailure.cancelled,
      );
      await plan.body.listened.future.timeout(_limit);

      token.cancel(_secret);
      await checked;
      await plan.body.cancelled.future.timeout(_limit);
      _expectCancelledSource(plan.body);
    });

    test(
      'controlled body chunks complete without requiring incidental pauses',
      () async {
        final h = _Fixture();
        final bytes = _png();
        final plan = h.makePlan(
          controlled: true,
          sync: true,
          headers: _headers(bytes.length),
        );
        h.plans.add(plan);

        final result = h.load();
        await plan.body.listened.future.timeout(_limit);

        plan.body.add(Uint8List.sublistView(bytes, 0, 8));

        await plan.body.firstChunkDelivered.future.timeout(_limit);
        expect(plan.body.deliveredChunks, 1);

        plan.body.add(Uint8List.sublistView(bytes, 8));
        plan.body.end();

        expect(await result, orderedEquals(bytes));
        expect(plan.body.deliveredChunks, 2);
        expect(h.adapter.calls, hasLength(1));
        expect(plan.body.resumeAfterCancel, 0);
      },
    );

    test(
      'probe observes an explicitly held subscription pause and resume',
      () async {
        final probe = _ProbeStream(sync: true);
        final bytes = _png();
        final received = Completer<Uint8List>();

        final subscription = probe.listen((chunk) {
          received.complete(Uint8List.fromList(chunk));
        });

        addTearDown(() async {
          try {
            await subscription.cancel().timeout(_limit);
          } finally {
            probe.dispose();
          }
        });

        await probe.listened.future.timeout(_limit);

        subscription.pause();
        await probe.paused.future.timeout(_limit);

        expect(subscription.isPaused, isTrue);
        expect(probe.pauseCalls, 1);

        probe.add(bytes);

        expect(probe.deliveredChunks, 0);
        expect(received.isCompleted, isFalse);

        subscription.resume();
        await probe.resumed.future.timeout(_limit);

        expect(await received.future.timeout(_limit), orderedEquals(bytes));
        expect(subscription.isPaused, isFalse);
        expect(probe.deliveredChunks, 1);
        expect(probe.pauseCalls, 1);
        expect(probe.resumeCalls, 1);

        await subscription.cancel().timeout(_limit);
        await probe.cancelled.future.timeout(_limit);

        _expectCancelledSource(probe);
      },
    );

    test('cancellation after first body chunk stops consumption without '
        'resuming detached upstream', () async {
      final h = _Fixture();
      final bytes = _png();
      final plan = h.makePlan(
        controlled: true,
        sync: true,
        headers: _headers(bytes.length),
      );
      final token = CancelToken();
      h.plans.add(plan);

      final checked = _failure(
        h.load(token: token),
        ProfileImageLoadFailure.cancelled,
      );

      await plan.body.listened.future.timeout(_limit);
      plan.body.add(Uint8List.sublistView(bytes, 0, 8));

      await plan.body.firstChunkDelivered.future.timeout(_limit);
      expect(plan.body.deliveredChunks, 1);

      token.cancel(_secret);

      await checked;
      await plan.body.cancelled.future.timeout(_limit);
      await h.adapter.calls.single.cancelled.future.timeout(_limit);

      _expectCancelledSource(plan.body);

      final delivered = plan.body.deliveredChunks;

      // sync: true makes any incorrect continued source delivery
      // observable during this add(), without an arbitrary delay.
      plan.body.add(Uint8List.sublistView(bytes, 8));

      expect(plan.body.deliveredChunks, delivered);
      expect(h.adapter.calls, hasLength(1));
    });

    test('overall deadline after first body chunk remains timeout', () async {
      final clock = _Clock(_controlledOverall);
      addTearDown(clock.cancelAll);

      await clock.run(() async {
        final h = _Fixture(overallTimeout: _controlledOverall);
        final bytes = _png();
        final plan = h.makePlan(
          controlled: true,
          sync: true,
          headers: _headers(bytes.length),
        );
        final token = CancelToken();
        h.plans.add(plan);

        final checked = _failure(
          h.load(token: token),
          ProfileImageLoadFailure.timeout,
        );

        await plan.body.listened.future.timeout(_limit);
        plan.body.add(Uint8List.sublistView(bytes, 0, 8));

        await plan.body.firstChunkDelivered.future.timeout(_limit);
        expect(plan.body.deliveredChunks, 1);

        // Fire the actual controlled overall timer after body delivery,
        // independently of any incidental pause/resume notification.
        clock.fireActive();

        final error = await checked;
        await plan.body.cancelled.future.timeout(_limit);
        await h.adapter.calls.single.cancelled.future.timeout(_limit);

        expect(token.isCancelled, isFalse);
        _expectCancelledSource(plan.body);

        final delivered = plan.body.deliveredChunks;
        plan.body.add(Uint8List.sublistView(bytes, 8));

        expect(plan.body.deliveredChunks, delivered);
        expect(h.adapter.calls, hasLength(1));

        // A later caller cancellation must not replace the first failure.
        token.cancel(_secret);
        expect(error.category, ProfileImageLoadFailure.timeout);

        await h.close();
        clock.expectInactive();
      });
    });

    test(
      'overall deadline aborts headers and observes later cancellation error',
      () async {
        final clock = _Clock(_controlledOverall);
        addTearDown(clock.cancelAll);

        await clock.run(() async {
          final h = _Fixture(overallTimeout: _controlledOverall);
          final gate = h.gate();
          final plan = h.makePlan(
            headerGate: gate,
            transportFailure: DioExceptionType.cancel,
          );
          h.plans.add(plan);

          final checked = _failure(h.load(), ProfileImageLoadFailure.timeout);
          await gate.reached;

          clock.fireActive();
          final error = await checked;
          await h.adapter.calls.single.cancelled.future.timeout(_limit);

          gate.release();
          await h.adapter.calls.single.finished.future.timeout(_limit);

          expect(error.category, ProfileImageLoadFailure.timeout);
          expect(h.adapter.calls, hasLength(1));

          await h.close();
          clock.expectInactive();
        });
      },
    );

    test('receive inactivity timeout cancels a stalled body', () async {
      const receive = Duration(seconds: 1);
      final clock = _Clock(receive);
      addTearDown(clock.cancelAll);

      await clock.run(() async {
        final h = _Fixture(receiveTimeout: receive);
        final plan = h.makePlan(controlled: true);
        h.plans.add(plan);

        final checked = _failure(h.load(), ProfileImageLoadFailure.timeout);
        await plan.body.listened.future.timeout(_limit);

        clock.fireActive();
        await checked;
        await plan.body.cancelled.future.timeout(_limit);

        await h.close();
        clock.expectInactive();
      });
    });

    test(
      'disposing cancels concurrent loads and blocks further dispatch',
      () async {
        final h = _Fixture();
        final first = h.makePlan(controlled: true);
        final second = h.makePlan(controlled: true);
        final tokenA = CancelToken();
        final tokenB = CancelToken();
        h.plans.addAll([first, second]);

        final checkedA = _failure(
          h.load(token: tokenA),
          ProfileImageLoadFailure.cancelled,
        );
        final checkedB = _failure(
          h.load(token: tokenB),
          ProfileImageLoadFailure.cancelled,
        );

        await first.body.listened.future.timeout(_limit);
        await second.body.listened.future.timeout(_limit);

        h.loader.dispose();
        h.loader.dispose();

        await Future.wait([checkedA, checkedB]);
        await first.body.cancelled.future.timeout(_limit);
        await second.body.cancelled.future.timeout(_limit);

        expect(tokenA.isCancelled, isFalse);
        expect(tokenB.isCancelled, isFalse);
        expect(h.adapter.closeCalls, 1);

        await _failure(h.load(), ProfileImageLoadFailure.disposed);
        expect(h.adapter.calls, hasLength(2));
      },
    );

    test('cancelling one load leaves another load usable', () async {
      final h = _Fixture();
      final bytes = _png();
      final first = h.makePlan(controlled: true);
      final second = h.makePlan(
        controlled: true,
        headers: _headers(bytes.length),
      );
      final tokenA = CancelToken();
      final tokenB = CancelToken();
      h.plans.addAll([first, second]);

      final checkedA = _failure(
        h.load(token: tokenA),
        ProfileImageLoadFailure.cancelled,
      );
      final resultB = h.load(token: tokenB);

      await first.body.listened.future.timeout(_limit);
      await second.body.listened.future.timeout(_limit);

      tokenA.cancel(_secret);
      await checkedA;

      expect(tokenB.isCancelled, isFalse);
      second.body.add(bytes);
      second.body.end();

      expect(await resultB, orderedEquals(bytes));
      expect(tokenB.isCancelled, isFalse);
      expect(identical(h.adapter.calls[0].transportToken, tokenA), isFalse);
      expect(identical(h.adapter.calls[1].transportToken, tokenB), isFalse);
    });

    test(
      'successful cleanup does not cancel or populate caller token',
      () async {
        final h = _Fixture();
        final token = CancelToken();

        expect(await h.load(token: token), isNotNull);

        expect(token.isCancelled, isFalse);
        expect(token.requestOptions, isNull);
        expect(h.adapter.calls, hasLength(1));
      },
    );
  });

  group('Failure safety and no automatic retries', () {
    for (final type in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.receiveTimeout,
      DioExceptionType.connectionError,
      DioExceptionType.badCertificate,
    ]) {
      test('$type is mapped safely without retry', () async {
        final h = _Fixture();
        h.plans.add(h.makePlan(transportFailure: type));

        final timeout =
            type == DioExceptionType.connectionTimeout ||
            type == DioExceptionType.receiveTimeout;

        await _failure(
          h.load(),
          timeout
              ? ProfileImageLoadFailure.timeout
              : ProfileImageLoadFailure.network,
        );

        expect(h.adapter.calls, hasLength(1));
      });
    }

    test('unexpected operational failure exposes no private text', () async {
      final h = _Fixture();
      h.plans.add(h.makePlan(rawFailure: StateError(_secret)));

      await _failure(h.load(), ProfileImageLoadFailure.network);
      expect(h.adapter.calls, hasLength(1));
    });

    test('stream failure is sanitized and cancels the source', () async {
      final h = _Fixture();
      final plan = h.makePlan(controlled: true);
      h.plans.add(plan);

      final checked = _failure(h.load(), ProfileImageLoadFailure.network);
      await plan.body.listened.future.timeout(_limit);

      plan.body._controller.addError(StateError(_secret));
      await checked;
      await plan.body.cancelled.future.timeout(_limit);
    });

    test(
      'explicit repeated loads fetch again without a persistent cache',
      () async {
        final h = _Fixture();

        expect(await h.load(), isNotNull);
        expect(await h.load(), isNotNull);

        expect(h.adapter.calls, hasLength(2));
      },
    );

    test('ordinary success cleans up the controlled overall timer', () async {
      final clock = _Clock(_controlledOverall);
      addTearDown(clock.cancelAll);

      await clock.run(() async {
        final h = _Fixture(overallTimeout: _controlledOverall);

        expect(await h.load(), isNotNull);
        clock.expectInactive();

        await h.close();
      });
    });
  });
}
