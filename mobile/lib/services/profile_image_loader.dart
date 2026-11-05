import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../config/api_config.dart';
import 'profile_service.dart';

typedef ProfileImageUrlResolver = Uri? Function(String? imageUrl);

enum ProfileImageLoadFailure {
  cancelled,
  timeout,
  tooLarge,
  httpRejected,
  invalidImage,
  network,
  disposed,
  unsupportedPlatform,
}

class ProfileImageLoadException implements Exception {
  const ProfileImageLoadException(this.category, {this.statusCode});

  final ProfileImageLoadFailure category;
  final int? statusCode;

  String get userMessage => switch (category) {
    ProfileImageLoadFailure.cancelled => 'Photo loading was cancelled.',
    ProfileImageLoadFailure.timeout =>
      'The photo took too long to load. Please try again.',
    ProfileImageLoadFailure.tooLarge => 'This photo is too large to display.',
    ProfileImageLoadFailure.httpRejected =>
      'The photo is currently unavailable.',
    ProfileImageLoadFailure.invalidImage =>
      'This photo could not be displayed.',
    ProfileImageLoadFailure.network =>
      'The photo could not be loaded. Please try again.',
    ProfileImageLoadFailure.disposed => 'Photo loading is no longer available.',
    ProfileImageLoadFailure.unsupportedPlatform =>
      'Photo loading is not supported on this platform.',
  };

  @override
  String toString() =>
      'ProfileImageLoadException(${category.name}, statusCode: $statusCode)';
}

const _invalidImage = ProfileImageLoadException(
  ProfileImageLoadFailure.invalidImage,
  statusCode: 200,
);

const _tooLarge = ProfileImageLoadException(
  ProfileImageLoadFailure.tooLarge,
  statusCode: 200,
);

const _cancelled = ProfileImageLoadException(ProfileImageLoadFailure.cancelled);

const _timedOut = ProfileImageLoadException(ProfileImageLoadFailure.timeout);

/// Credential-free native image downloads.
///
/// Production must supply ProfileService.resolveProfileImageUrl.
/// The optional adapter is trusted test infrastructure.
///
/// This service does not decode images, publish account state, retry,
/// persist bytes, or manage authentication.
class ProfileImageLoader {
  ProfileImageLoader({
    required this._resolveUrl,
    HttpClientAdapter? adapter,
    Duration connectTimeout = defaultConnectTimeout,
    Duration receiveTimeout = defaultReceiveTimeout,
    Duration overallTimeout = defaultOverallTimeout,
  }) : _overallTimeout = _boundedDuration(
         overallTimeout,
         defaultOverallTimeout,
       ) {
    _dio = Dio(
      BaseOptions(
        method: 'GET',
        connectTimeout: _boundedDuration(connectTimeout, defaultConnectTimeout),
        receiveTimeout: _boundedDuration(receiveTimeout, defaultReceiveTimeout),
        responseType: ResponseType.stream,
        followRedirects: false,
        maxRedirects: 0,
        receiveDataWhenStatusError: false,
        validateStatus: (status) => status == 200,
        headers: const {
          'Accept': 'image/jpeg, image/png, image/webp',
          'Accept-Encoding': 'identity',
        },
      ),
    );

    _dio.httpClientAdapter = _ImageAdapter(adapter ?? _dio.httpClientAdapter);
  }

  static const defaultConnectTimeout = Duration(seconds: 5);
  static const defaultReceiveTimeout = Duration(seconds: 10);
  static const defaultOverallTimeout = Duration(seconds: 20);
  static const maxImageBytes = ProfileService.maxProfileImageBytes;

  static const _operationKey = 'roadassist_profile_image_operation';

  final ProfileImageUrlResolver _resolveUrl;
  final Duration _overallTimeout;
  final Set<_ImageRequest> _active = <_ImageRequest>{};

  late final Dio _dio;
  bool _disposed = false;

  /// Returns null for a missing/rejected URL without dispatching HTTP.
  ///
  /// The caller's token is observed only. It is never passed to Dio,
  /// cancelled by this loader, or populated with RequestOptions.
  Future<Uint8List?> load(String? imageUrl, {CancelToken? cancelToken}) async {
    _requireAvailable();

    if (cancelToken?.isCancelled ?? false) {
      throw _cancelled;
    }

    final Uri? uri;
    try {
      // Preserve the existing original-string validation boundary.
      uri = _resolveUrl(imageUrl);
    } catch (_) {
      throw _invalidImage;
    }

    _requireAvailable();

    if (cancelToken?.isCancelled ?? false) {
      throw _cancelled;
    }

    if (uri == null || !_sameBackendOrigin(uri)) {
      return null;
    }

    if (kIsWeb) {
      throw const ProfileImageLoadException(
        ProfileImageLoadFailure.unsupportedPlatform,
      );
    }

    final request = _ImageRequest(_overallTimeout, cancelToken);
    _active.add(request);

    try {
      request.check();

      final response = await request.waitFor(
        _dio.getUri<ResponseBody>(
          uri,
          options: Options(
            method: 'GET',
            responseType: ResponseType.stream,
            followRedirects: false,
            maxRedirects: 0,
            receiveDataWhenStatusError: false,
            validateStatus: (status) => status == 200,
            extra: {_operationKey: request},
          ),
          cancelToken: request.transportToken,
        ),
      );

      request.check();

      final body = response.data;
      if (response.statusCode != 200 || body == null) {
        throw ProfileImageLoadException(
          ProfileImageLoadFailure.httpRejected,
          statusCode: response.statusCode,
        );
      }

      final bytes = await _collect(body.stream, request);
      request.check();
      _validateSignature(bytes, request.mimeType);
      request.check();

      return bytes;
    } catch (error) {
      final failure = request.failure ?? _safeFailure(error);
      request.stop(failure);
      throw failure;
    } finally {
      request.finish();
      _active.remove(request);
    }
  }

  Future<Uint8List> _collect(
    Stream<Uint8List> stream,
    _ImageRequest request,
  ) async {
    final iterator = StreamIterator<Uint8List>(stream);
    final builder = BytesBuilder(copy: false);

    try {
      while (await request.waitFor(iterator.moveNext())) {
        request.check();
        final chunk = iterator.current;

        // The raw adapter guard enforces the cap before Dio receives
        // chunks. Retain a second check at the accumulation boundary.
        if (chunk.length > maxImageBytes - builder.length) {
          throw _tooLarge;
        }

        builder.add(chunk);
      }

      request.check();

      if (builder.length == 0 ||
          (request.declaredLength != null &&
              builder.length != request.declaredLength)) {
        throw _invalidImage;
      }

      return builder.takeBytes();
    } finally {
      builder.clear();
      try {
        _observeCleanup(iterator.cancel());
      } catch (_) {
        // Transport/source cancellation is independently owned below.
      }
    }
  }

  void _requireAvailable() {
    if (_disposed) {
      throw const ProfileImageLoadException(ProfileImageLoadFailure.disposed);
    }
  }

  /// Idempotent. Cancels active work and closes only this loader's Dio.
  void dispose() {
    if (_disposed) {
      return;
    }

    _disposed = true;

    for (final request in _active.toList(growable: false)) {
      request.stop(_cancelled);
    }

    try {
      _dio.close(force: true);
    } catch (_) {
      // Cancellation was already initiated; expose no raw adapter error.
    }
  }
}

class _ImageRequest {
  _ImageRequest(this._overallTimeout, this._callerToken) {
    _clock.start();
    _deadline = Timer(_overallTimeout, () {
      stop((_callerToken?.isCancelled ?? false) ? _cancelled : _timedOut);
    });

    final caller = _callerToken;
    if (caller != null) {
      final reference = WeakReference<_ImageRequest>(this);

      unawaited(
        caller.whenCancel.then<void>((_) {
          final request = reference.target;
          if (request != null && !request._finished) {
            request.stop(_cancelled);
          }
        }),
      );
    }
  }

  final CancelToken transportToken = CancelToken();
  final Duration _overallTimeout;
  final Stopwatch _clock = Stopwatch();
  final Completer<void> _aborted = Completer<void>();

  CancelToken? _callerToken;
  late final Timer _deadline;

  ProfileImageLoadException? failure;
  String? mimeType;
  int? declaredLength;

  StreamSubscription<Uint8List>? _sourceSubscription;
  Stream<Uint8List>? _unstartedSource;
  StreamController<Uint8List>? _guardSink;

  int _received = 0;
  bool _outputPaused = false;
  bool _sourceDetached = false;
  bool _finished = false;

  void check() {
    if (_finished) {
      throw _cancelled;
    }

    if (_callerToken?.isCancelled ?? false) {
      stop(_cancelled);
    }

    if (failure == null && _clock.elapsed >= _overallTimeout) {
      stop(_timedOut);
    }

    final stopped = failure;
    if (stopped != null) {
      throw stopped;
    }
  }

  Future<T> waitFor<T>(Future<T> work) {
    // Observe work before checking state. The Future may already have
    // started, and its eventual failure must remain handled.
    return Future.any<T>([work, _aborted.future.then<T>((_) => throw failure!)])
        .then<T>((value) {
          check();
          return value;
        });
  }

  Stream<Uint8List> guard(Stream<Uint8List> source) {
    check();
    _unstartedSource = source;

    late final StreamController<Uint8List> sink;

    // Asynchronous delivery prevents source callbacks during listen()
    // from delivering into Dio before Dio finishes its own setup.
    sink = StreamController<Uint8List>(
      onListen: () {
        _unstartedSource = null;

        try {
          check();

          final subscription = source.listen(
            (chunk) => _receive(chunk, sink),
            onError: (Object error, StackTrace _) {
              stop(_safeFailure(error));
            },
            onDone: () {
              _sourceSubscription = null;
              _sourceDetached = true;

              if (failure != null || _finished) {
                return;
              }

              if (_received == 0 ||
                  (declaredLength != null && _received != declaredLength)) {
                stop(_invalidImage);
              } else {
                _closeSink();
              }
            },
            cancelOnError: true,
          );

          // A synchronous callback may have completed/cancelled the
          // operation before source.listen() returned its subscription.
          if (_sourceDetached || failure != null || _finished) {
            _cancelSubscription(subscription);
            return;
          }

          _sourceSubscription = subscription;
          _applyPauseState();
        } catch (error) {
          _discardStream(source);
          stop(_safeFailure(error));
        }
      },
      onPause: () {
        _outputPaused = true;
        _applyPauseState();
      },
      onResume: () {
        _outputPaused = false;
        _applyPauseState();
      },
      onCancel: _closeSource,
    );

    _guardSink = sink;
    return sink.stream;
  }

  void _receive(Uint8List chunk, StreamController<Uint8List> sink) {
    if (_sourceDetached || _finished || failure != null) {
      return;
    }

    try {
      check();

      if (chunk.length > ProfileImageLoader.maxImageBytes - _received) {
        throw _tooLarge;
      }

      final nextLength = _received + chunk.length;
      if (declaredLength != null && nextLength > declaredLength!) {
        throw _invalidImage;
      }

      _received = nextLength;

      if (chunk.isNotEmpty && !sink.isClosed) {
        // Do not retain a mutable adapter-owned buffer.
        sink.add(Uint8List.fromList(chunk));
      }
    } catch (error) {
      stop(_safeFailure(error));
    }
  }

  void _applyPauseState() {
    final subscription = _sourceSubscription;

    if (subscription == null ||
        _sourceDetached ||
        _finished ||
        failure != null) {
      return;
    }

    try {
      final paused = subscription.isPaused;

      // Recheck ownership before invoking a potentially reentrant
      // subscription method.
      if (!identical(_sourceSubscription, subscription) ||
          _sourceDetached ||
          _finished ||
          failure != null) {
        return;
      }

      if (_outputPaused && !paused) {
        subscription.pause();
      } else if (!_outputPaused && paused) {
        subscription.resume();
      }

      // No state writes after pause/resume: synchronous callbacks may
      // have cancelled or detached the subscription.
    } catch (error) {
      stop(_safeFailure(error));
    }
  }

  void stop(ProfileImageLoadException reason) {
    if (_finished || failure != null) {
      return;
    }

    failure = reason;
    _deadline.cancel();

    if (!_aborted.isCompleted) {
      _aborted.complete();
    }

    _cancelTransport();
    _closeSource();
  }

  void _cancelTransport() {
    if (!transportToken.isCancelled) {
      transportToken.cancel();
    }
  }

  void _closeSource() {
    // Detach before cancellation so reentrant/late resume callbacks
    // cannot revive the old upstream subscription.
    _sourceDetached = true;

    final subscription = _sourceSubscription;
    _sourceSubscription = null;
    if (subscription != null) {
      _cancelSubscription(subscription);
    }

    final unstarted = _unstartedSource;
    _unstartedSource = null;
    if (unstarted != null) {
      _discardStream(unstarted);
    }

    _closeSink();
  }

  void _closeSink() {
    final sink = _guardSink;
    _guardSink = null;

    if (sink != null && !sink.isClosed) {
      _observeCleanup(sink.close());
    }
  }

  void finish() {
    if (_finished) {
      return;
    }

    _finished = true;
    _deadline.cancel();
    _clock.stop();
    _callerToken = null;

    _cancelTransport();
    _closeSource();
  }
}

class _ImageAdapter implements HttpClientAdapter {
  _ImageAdapter(this._delegate);

  final HttpClientAdapter _delegate;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final request = options.extra[ProfileImageLoader._operationKey];
    if (request is! _ImageRequest) {
      throw _invalidImage;
    }

    ResponseBody? response;
    var sourceBound = false;

    try {
      request.check();

      final forbiddenHeader = options.headers.keys.any(
        (name) => const {
          'authorization',
          'cookie',
          'proxy-authorization',
        }.contains(name.toLowerCase()),
      );

      if (options.method.toUpperCase() != 'GET' ||
          options.data != null ||
          requestStream != null ||
          options.followRedirects ||
          options.maxRedirects != 0 ||
          forbiddenHeader) {
        throw _invalidImage;
      }

      response = await _delegate.fetch(options, requestStream, cancelFuture);
      request.check();

      if (response.statusCode != 200 ||
          response.isRedirect ||
          (response.redirects?.isNotEmpty ?? false)) {
        throw ProfileImageLoadException(
          ProfileImageLoadFailure.httpRejected,
          statusCode: response.statusCode,
        );
      }

      final metadata = _validateHeaders(response.headers);
      request.mimeType = metadata.mime;
      request.declaredLength = metadata.length;

      final stream = request.guard(response.stream);
      sourceBound = true;

      // Only validated canonical metadata enters Dio's response wrapper.
      return ResponseBody(
        stream,
        200,
        headers: {
          'content-type': [metadata.mime],
          if (metadata.length != null)
            'content-length': [metadata.length.toString()],
        },
      );
    } catch (error) {
      final failure = request.failure ?? _safeFailure(error);
      request.stop(failure);

      if (response != null && !sourceBound) {
        _discardStream(response.stream);
      }

      throw failure;
    }
  }

  @override
  void close({bool force = false}) {
    _delegate.close(force: force);
  }
}

({String mime, int? length}) _validateHeaders(
  Map<String, List<String>> headers,
) {
  final contentType = _singleHeader(headers, 'content-type');
  if (contentType == null) {
    throw _invalidImage;
  }

  final String mime;
  try {
    final parsed = DioMediaType.parse(contentType);
    mime = '${parsed.type.toLowerCase()}/${parsed.subtype.toLowerCase()}';
  } catch (_) {
    throw _invalidImage;
  }

  if (!const {'image/jpeg', 'image/png', 'image/webp'}.contains(mime)) {
    throw _invalidImage;
  }

  final encoding = _singleHeader(headers, 'content-encoding');
  if (encoding != null && encoding.toLowerCase() != 'identity') {
    throw _invalidImage;
  }

  final value = _singleHeader(headers, 'content-length');
  int? length;

  if (value != null) {
    if (!RegExp(r'^[0-9]+$').hasMatch(value)) {
      throw _invalidImage;
    }

    length = int.tryParse(value);
    if (length == null || length == 0) {
      throw _invalidImage;
    }

    if (length > ProfileImageLoader.maxImageBytes) {
      throw _tooLarge;
    }
  }

  return (mime: mime, length: length);
}

String? _singleHeader(Map<String, List<String>> headers, String name) {
  String? result;

  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != name) {
      continue;
    }

    // Reject repetitions, including differently cased raw header keys.
    if (result != null || entry.value.length != 1) {
      throw _invalidImage;
    }

    final raw = entry.value.single;
    if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(raw)) {
      throw _invalidImage;
    }

    result = raw.trim();
    if (result.isEmpty) {
      throw _invalidImage;
    }
  }

  return result;
}

Duration _boundedDuration(Duration value, Duration maximum) {
  if (value <= Duration.zero || value > maximum) {
    throw ArgumentError(
      'Image-loader timeouts must be positive and no greater '
      'than their production defaults.',
    );
  }
  return value;
}

bool _sameBackendOrigin(Uri uri) {
  try {
    final backend = Uri.tryParse(ApiConfig.baseUrl);

    return backend != null &&
        backend.hasAuthority &&
        backend.host.isNotEmpty &&
        backend.userInfo.isEmpty &&
        !backend.hasQuery &&
        !backend.hasFragment &&
        (backend.scheme == 'http' || backend.scheme == 'https') &&
        uri.hasAuthority &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.scheme == backend.scheme &&
        uri.host.toLowerCase() == backend.host.toLowerCase() &&
        uri.port == backend.port;
  } catch (_) {
    return false;
  }
}

ProfileImageLoadException _safeFailure(Object error) {
  if (error is ProfileImageLoadException) {
    return error;
  }

  if (error is DioException) {
    final cause = error.error;
    if (cause is ProfileImageLoadException) {
      return cause;
    }

    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return _timedOut;
      case DioExceptionType.cancel:
        return _cancelled;
      case DioExceptionType.badResponse:
        return ProfileImageLoadException(
          ProfileImageLoadFailure.httpRejected,
          statusCode: error.response?.statusCode,
        );
      case DioExceptionType.connectionError:
      case DioExceptionType.badCertificate:
      case DioExceptionType.unknown:
        break;
    }
  }

  return const ProfileImageLoadException(ProfileImageLoadFailure.network);
}

void _validateSignature(Uint8List bytes, String? mime) {
  final valid = switch (mime) {
    'image/jpeg' => _plausibleJpeg(bytes),
    'image/png' => _plausiblePng(bytes),
    'image/webp' => _plausibleWebp(bytes),
    _ => false,
  };

  if (!valid) {
    throw _invalidImage;
  }
}

bool _plausibleJpeg(Uint8List bytes) {
  if (bytes.length < 4 || !_matches(bytes, 0, const [0xFF, 0xD8])) {
    return false;
  }

  var offset = 2;
  while (offset < bytes.length && bytes[offset] == 0xFF) {
    offset++;
  }

  if (offset == 2 || offset >= bytes.length) {
    return false;
  }

  final marker = bytes[offset];

  if (marker == 0x00 ||
      marker == 0xD8 ||
      marker == 0xD9 ||
      (marker >= 0xD0 && marker <= 0xD7)) {
    return false;
  }

  // TEM is a parameterless marker. Other accepted first markers need
  // a plausible length-prefixed segment.
  if (marker == 0x01) {
    return true;
  }

  if (offset + 2 >= bytes.length) {
    return false;
  }

  final length = (bytes[offset + 1] << 8) | bytes[offset + 2];

  // Basic framing only. Do not require EOI at physical end-of-file:
  // legitimate decoders can ignore trailing bytes after the codestream.
  return length >= 2 && length <= bytes.length - offset - 1;
}

bool _plausiblePng(Uint8List bytes) {
  if (bytes.length < 33 ||
      !_matches(bytes, 0, const [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
      ])) {
    return false;
  }

  final data = ByteData.sublistView(bytes);
  final width = data.getUint32(16);
  final height = data.getUint32(20);
  final depths = switch (bytes[25]) {
    0 => const [1, 2, 4, 8, 16],
    2 || 4 || 6 => const [8, 16],
    3 => const [1, 2, 4, 8],
    _ => const <int>[],
  };

  return data.getUint32(8) == 13 &&
      _matches(bytes, 12, const [0x49, 0x48, 0x44, 0x52]) &&
      width > 0 &&
      height > 0 &&
      width <= 0x7FFFFFFF &&
      height <= 0x7FFFFFFF &&
      depths.contains(bytes[24]) &&
      bytes[26] == 0 &&
      bytes[27] == 0 &&
      bytes[28] <= 1;
}

bool _plausibleWebp(Uint8List bytes) {
  if (bytes.length < 20 ||
      !_matches(bytes, 0, const [0x52, 0x49, 0x46, 0x46]) ||
      !_matches(bytes, 8, const [0x57, 0x45, 0x42, 0x50])) {
    return false;
  }

  final data = ByteData.sublistView(bytes);
  final length = data.getUint32(16, Endian.little);
  final paddedLength = length + (length.isOdd ? 1 : 0);

  // Validate bounds before inspecting any first-chunk payload byte.
  if (data.getUint32(4, Endian.little) != bytes.length - 8 ||
      paddedLength > bytes.length - 20) {
    return false;
  }

  if (_matches(bytes, 12, const [0x56, 0x50, 0x38, 0x20])) {
    return length >= 10 && _matches(bytes, 23, const [0x9D, 0x01, 0x2A]);
  }

  if (_matches(bytes, 12, const [0x56, 0x50, 0x38, 0x4C])) {
    return length >= 5 && bytes[20] == 0x2F;
  }

  return _matches(bytes, 12, const [0x56, 0x50, 0x38, 0x58]) && length == 10;
}

bool _matches(Uint8List bytes, int offset, List<int> expected) {
  if (offset < 0 || offset + expected.length > bytes.length) {
    return false;
  }

  for (var index = 0; index < expected.length; index++) {
    if (bytes[offset + index] != expected[index]) {
      return false;
    }
  }
  return true;
}

void _observeCleanup(Future<dynamic> work) {
  unawaited(work.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
}

void _cancelSubscription(StreamSubscription<Uint8List> subscription) {
  try {
    _observeCleanup(subscription.cancel());
  } catch (_) {
    // Cleanup failure must not expose raw transport information.
  }
}

void _discardStream(Stream<Uint8List> stream) {
  try {
    final subscription = stream.listen(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _cancelSubscription(subscription);
  } catch (_) {
    // Cancel without collecting rejected response bytes.
  }
}
