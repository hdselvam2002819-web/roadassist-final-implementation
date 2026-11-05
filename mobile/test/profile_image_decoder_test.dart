import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/profile_image_decoder.dart';

const _limit = Duration(seconds: 5);
const _private = 'fictional-private-decoder-diagnostic';

Future<T> _wait<T>(Future<T> work) => work.timeout(_limit);

void _complete(Completer<void> completion) {
  if (!completion.isCompleted) {
    completion.complete();
  }
}

class _Gate {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future.timeout(_limit);

  Future<void> pause() {
    _complete(_entered);
    return _released.future;
  }

  void release() => _complete(_released);
}

void _expectSanitized(ProfileImageDecodeException error) {
  final text = '${error.userMessage}\n$error';

  expect(error.userMessage, isNotEmpty);
  expect(text, isNot(contains(_private)));
  expect(text, isNot(contains('StateError')));
  expect(text, isNot(contains('Exception:')));
}

Future<ProfileImageDecodeException> _failure(
  ProfileImageDecodeOperation operation,
  ProfileImageDecodeFailure expected,
) {
  return operation.result
      .then<ProfileImageDecodeException>(
        (_) => throw TestFailure('Expected a sanitized decoding failure.'),
        onError: (Object error, StackTrace _) {
          expect(error, isA<ProfileImageDecodeException>());

          final result = error as ProfileImageDecodeException;
          expect(result.category, expected);
          _expectSanitized(result);
          return result;
        },
      )
      .timeout(_limit);
}

Future<ProfileImageDecodeException> _corruptFailure(
  ProfileImageDecodeOperation operation,
) {
  return operation.result
      .then<ProfileImageDecodeException>(
        (_) => throw TestFailure('Corrupt image unexpectedly decoded.'),
        onError: (Object error, StackTrace _) {
          expect(error, isA<ProfileImageDecodeException>());

          final result = error as ProfileImageDecodeException;

          // Native codecs may reject truncated input while creating the
          // descriptor or later while decoding its raster.
          expect(
            result.category,
            anyOf(
              ProfileImageDecodeFailure.invalidImage,
              ProfileImageDecodeFailure.decodeFailed,
            ),
          );
          _expectSanitized(result);
          return result;
        },
      )
      .timeout(_limit);
}

/// A Dart implementation of the public FrameInfo interface.
/// Its image is always a real, bounded ui.Image handle.
class _Frame implements ui.FrameInfo {
  _Frame(this.image);

  @override
  final ui.Image image;

  @override
  Duration get duration => const Duration(milliseconds: 100);
}

/// Either a controlled descriptor or a forwarding real-engine descriptor.
///
/// No fake descriptor is passed into a native engine API.
class _Descriptor implements ui.ImageDescriptor {
  _Descriptor(
    this.h,
    this.sourceWidth,
    this.sourceHeight, {
    this.native,
    required this.failDispose,
  });

  final _Harness h;
  final int sourceWidth;
  final int sourceHeight;
  final ui.ImageDescriptor? native;
  final bool failDispose;

  int instantiateCalls = 0;
  int disposeCalls = 0;
  int? requestedWidth;
  int? requestedHeight;
  ui.TargetPixelFormat? requestedFormat;

  @override
  int get width => native?.width ?? sourceWidth;

  @override
  int get height => native?.height ?? sourceHeight;

  @override
  int get bytesPerPixel => native?.bytesPerPixel ?? 4;

  @override
  Future<ui.Codec> instantiateCodec({
    int? targetWidth,
    int? targetHeight,
    ui.TargetPixelFormat targetFormat = ui.TargetPixelFormat.dontCare,
  }) async {
    instantiateCalls++;
    requestedWidth = targetWidth;
    requestedHeight = targetHeight;
    requestedFormat = targetFormat;

    final gate = h.codecGate;
    h.codecGate = null;
    final error = h.codecError;

    if (error != null) {
      if (gate != null) {
        await gate.pause();
      }
      throw error;
    }

    final inner = native == null
        ? null
        : await native!.instantiateCodec(
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            targetFormat: targetFormat,
          );

    final codec = _Codec(
      h,
      targetWidth!,
      targetHeight!,
      native: inner,
      failDispose: h.failCodecDispose,
    );
    h.codecs.add(codec);

    if (gate != null) {
      await gate.pause();
    }

    return codec;
  }

  @override
  void dispose() {
    disposeCalls++;

    final callback = h.onDescriptorDispose;
    h.onDescriptorDispose = null;
    callback?.call();

    native?.dispose();

    if (failDispose) {
      throw StateError(_private);
    }
  }
}

/// Controlled codec or forwarding wrapper around an actual native codec.
class _Codec implements ui.Codec {
  _Codec(
    this.h,
    this.targetWidth,
    this.targetHeight, {
    this.native,
    required this.failDispose,
  }) : originalFrameCount = native?.frameCount ?? 3,
       originalRepetitionCount = native?.repetitionCount ?? 0;

  final _Harness h;
  final int targetWidth;
  final int targetHeight;
  final ui.Codec? native;
  final bool failDispose;
  final int originalFrameCount;
  final int originalRepetitionCount;

  int frameCalls = 0;
  int disposeCalls = 0;

  @override
  int get frameCount => originalFrameCount;

  @override
  int get repetitionCount => originalRepetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    frameCalls++;

    final gate = h.frameGate;
    h.frameGate = null;
    final error = h.frameError;

    if (error != null) {
      if (gate != null) {
        await gate.pause();
      }
      throw error;
    }

    final ui.FrameInfo frame;

    if (native != null) {
      frame = await native!.getNextFrame();
      h.images.add(frame.image);
    } else {
      frame = _Frame(
        await h.makeImage(
          h.outputWidth ?? targetWidth,
          h.outputHeight ?? targetHeight,
        ),
      );
    }

    // A pending frame owns its image until the frame is returned.
    if (gate != null) {
      await gate.pause();
    }

    return frame;
  }

  @override
  void dispose() {
    disposeCalls++;

    final callback = h.onCodecDispose;
    h.onCodecDispose = null;
    callback?.call();

    native?.dispose();

    if (failDispose) {
      throw StateError(_private);
    }
  }
}

class _Harness {
  _Harness({this.realEngine = false, bool defaults = false}) {
    decoder = defaults
        ? ProfileImageDecoder()
        : ProfileImageDecoder(
            createBuffer: _createBuffer,
            createDescriptor: _createDescriptor,
          );
    addTearDown(close);
  }

  final bool realEngine;
  late final ProfileImageDecoder decoder;

  int sourceWidth = 64;
  int sourceHeight = 32;
  int? outputWidth;
  int? outputHeight;

  Object? bufferError;
  Object? descriptorError;
  Object? codecError;
  Object? frameError;

  bool failCodecDispose = false;
  bool failDescriptorDispose = false;

  void Function()? onCodecDispose;
  void Function()? onDescriptorDispose;

  _Gate? bufferGate;
  _Gate? descriptorGate;
  _Gate? codecGate;
  _Gate? frameGate;

  int bufferCalls = 0;
  int descriptorCalls = 0;

  final buffers = <ui.ImmutableBuffer>[];
  final descriptors = <_Descriptor>[];
  final codecs = <_Codec>[];
  final inputs = <Uint8List>[];

  final images = HashSet<ui.Image>.identity();
  final transferred = HashSet<ui.Image>.identity();

  final _gates = <_Gate>[];
  final _operations = <ProfileImageDecodeOperation>[];
  final _observedResults = <Future<void>>[];

  bool _closed = false;

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);
    return result;
  }

  ProfileImageDecodeOperation start([Uint8List? bytes]) {
    final operation = decoder.decode(bytes ?? _png());
    _operations.add(operation);

    // Observe every successful handle, even if an assertion fails before
    // the test awaits result. Caller-owned handles are released in teardown.
    _observedResults.add(
      operation.result.then<void>((image) {
        images.add(image);
        transferred.add(image);
      }, onError: (Object _, StackTrace _) {}),
    );

    return operation;
  }

  Future<ui.Image> success(ProfileImageDecodeOperation operation) async {
    final image = await _wait(operation.result);
    await _wait(operation.settled);
    return image;
  }

  Future<ui.ImmutableBuffer> _createBuffer(Uint8List encoded) async {
    bufferCalls++;
    inputs.add(encoded);

    final gate = bufferGate;
    bufferGate = null;
    final error = bufferError;

    if (error != null) {
      if (gate != null) {
        await gate.pause();
      }
      throw error;
    }

    final buffer = await ui.ImmutableBuffer.fromUint8List(encoded);
    buffers.add(buffer);

    if (gate != null) {
      await gate.pause();
    }

    return buffer;
  }

  Future<ui.ImageDescriptor> _createDescriptor(
    ui.ImmutableBuffer buffer,
  ) async {
    descriptorCalls++;

    final gate = descriptorGate;
    descriptorGate = null;
    final error = descriptorError;
    final width = sourceWidth;
    final height = sourceHeight;
    final disposeFailure = failDescriptorDispose;

    if (error != null) {
      if (gate != null) {
        await gate.pause();
      }
      throw error;
    }

    final inner = realEngine ? await ui.ImageDescriptor.encoded(buffer) : null;

    final descriptor = _Descriptor(
      this,
      width,
      height,
      native: inner,
      failDispose: disposeFailure,
    );
    descriptors.add(descriptor);

    if (gate != null) {
      await gate.pause();
    }

    return descriptor;
  }

  Future<ui.Image> makeImage(int width, int height) async {
    // Controlled metadata may describe 20 million pixels, but a fixture
    // must never allocate that raster. Only bounded preview images exist.
    if (width <= 0 || height <= 0 || width > 1024 || height > 1024) {
      throw StateError('Unsafe test-image allocation requested.');
    }

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      ui.Paint()..color = const ui.Color(0xFF336699),
    );

    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(width, height);
      images.add(image);
      return image;
    } finally {
      picture.dispose();
    }
  }

  void own(ui.Image image) {
    images.add(image);
    transferred.add(image);
  }

  void expectReleasedEngineHandles() {
    for (final buffer in buffers) {
      expect(buffer.debugDisposed, isTrue);
    }
    for (final descriptor in descriptors) {
      expect(descriptor.disposeCalls, 1);
    }
    for (final codec in codecs) {
      expect(codec.disposeCalls, 1);
    }
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    decoder.dispose();

    for (final gate in _gates) {
      gate.release();
    }

    try {
      await _wait(
        Future.wait<void>(_operations.map((operation) => operation.settled)),
      );
      await _wait(Future.wait<void>(_observedResults));

      expectReleasedEngineHandles();

      for (final image in images) {
        if (!transferred.contains(image)) {
          expect(
            image.debugDisposed,
            isTrue,
            reason: 'An unpublished image must have been disposed.',
          );
        }
      }
    } finally {
      // Cleanup still runs after a failing assertion. It does not replace
      // the preceding ownership assertions.
      for (final image in images) {
        if (!image.debugDisposed) {
          image.dispose();
        }
      }

      for (final codec in codecs) {
        if (codec.disposeCalls == 0) {
          try {
            codec.dispose();
          } catch (_) {}
        }
      }

      for (final descriptor in descriptors) {
        if (descriptor.disposeCalls == 0) {
          try {
            descriptor.dispose();
          } catch (_) {}
        }
      }

      for (final buffer in buffers) {
        if (!buffer.debugDisposed) {
          buffer.dispose();
        }
      }
    }
  }
}

// Pure in-memory fixtures, following the existing image-test pattern.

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

Uint8List _png({int width = 1, int height = 1, int? targetSize}) {
  if (width <= 0 ||
      height <= 0 ||
      width > 2048 ||
      height > 2048 ||
      width * height > 2000000) {
    throw ArgumentError('Real PNG fixtures must remain small.');
  }

  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8)
    ..setUint8(9, 6);

  final stride = width * 4 + 1;
  final scanlines = Uint8List(height * stride);

  for (var y = 0; y < height; y++) {
    var offset = y * stride;
    scanlines[offset++] = 0;
    for (var x = 0; x < width; x++) {
      scanlines[offset++] = 0x33;
      scanlines[offset++] = 0x66;
      scanlines[offset++] = 0x99;
      scanlines[offset++] = 0xFF;
    }
  }

  final compressed = ZLibEncoder().convert(scanlines);

  Uint8List build(int? padding) {
    final output = BytesBuilder(copy: false)
      ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

    _pngChunk(output, 'IHDR', header.buffer.asUint8List());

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
    throw ArgumentError('Requested PNG size is too small.');
  }

  final result = build(padding);
  if (result.length != targetSize) {
    throw StateError('Incorrect PNG fixture length.');
  }
  return result;
}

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

/// Two one-pixel GIF frames: red, then blue.
///
/// Decoder-only animation fixture. It does not change the picker/loader
/// policy, which rejects GIF for the actual profile-image workflow.
Uint8List _animatedGif() {
  final bytes = <int>[
    ...ascii.encode('GIF89a'),
    1,
    0,
    1,
    0,
    0x80,
    0,
    0,
    255,
    0,
    0,
    0,
    0,
    255,
  ];

  for (final pixelCode in [0x44, 0x4C]) {
    bytes.addAll([
      0x21,
      0xF9,
      4,
      0,
      10,
      0,
      0,
      0,
      0x2C,
      0,
      0,
      0,
      0,
      1,
      0,
      1,
      0,
      0,
      2,
      2,
      pixelCode,
      1,
      0,
    ]);
  }

  bytes.add(0x3B);
  return Uint8List.fromList(bytes);
}

void main() {
  // Initializing the binding does not put ordinary test() bodies inside
  // testWidgets/runTest FakeAsync.
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Real engine integration', () {
    test(
      'default constructor decodes and transfers a real PNG image',
      () async {
        final h = _Harness(defaults: true);
        final operation = h.start(_png());
        final image = await h.success(operation);

        expect(image.width, 1);
        expect(image.height, 1);
        expect(image.debugDisposed, isFalse);

        h.decoder.dispose();
        expect(image.debugDisposed, isFalse);

        image.dispose();
        expect(image.debugDisposed, isTrue);
      },
    );

    final formats = <String, Uint8List Function()>{
      'JPEG': _jpeg,
      'PNG': () => _png(),
      'WebP': _webp,
    };

    for (final entry in formats.entries) {
      test('${entry.key} decodes using real buffer/descriptor/codec', () async {
        final h = _Harness(realEngine: true);
        final image = await h.success(h.start(entry.value()));

        expect(image.width, 1);
        expect(image.height, 1);
        expect(image.debugDisposed, isFalse);
        expect(h.codecs.single.frameCalls, 1);
        h.expectReleasedEngineHandles();
      });
    }

    for (final shape in [
      (1024, 768, 512, 384),
      (768, 1024, 384, 512),
      (800, 800, 512, 512),
      (100, 50, 100, 50),
      (50, 100, 50, 100),
      (512, 512, 512, 512),
    ]) {
      test(
        'real ${shape.$1}x${shape.$2} becomes ${shape.$3}x${shape.$4}',
        () async {
          final h = _Harness(realEngine: true);
          final image = await h.success(
            h.start(_png(width: shape.$1, height: shape.$2)),
          );

          expect(image.width, shape.$3);
          expect(image.height, shape.$4);
          expect(image.width, lessThanOrEqualTo(512));
          expect(image.height, lessThanOrEqualTo(512));
        },
      );
    }

    test(
      'valid PNG at exactly five MiB is accepted by the real engine',
      () async {
        final h = _Harness(realEngine: true);
        final bytes = _png(targetSize: ProfileImageDecoder.maxEncodedBytes);

        expect(bytes.length, ProfileImageDecoder.maxEncodedBytes);

        final image = await h.success(h.start(bytes));

        expect(image.width, 1);
        expect(image.height, 1);
        expect(h.bufferCalls, 1);
        expect(h.descriptorCalls, 1);
      },
    );

    final corruptInputs = {
      'non-image': Uint8List.fromList(ascii.encode(_private)),
      'truncated PNG': Uint8List.sublistView(_png(), 0, 20),
      'truncated JPEG': Uint8List.fromList([0xFF, 0xD8, 0xFF]),
      'truncated WebP': Uint8List.sublistView(_webp(), 0, 12),
    };

    for (final entry in corruptInputs.entries) {
      test('${entry.key} is rejected with a sanitized failure', () async {
        final h = _Harness(realEngine: true);
        final operation = h.start(entry.value);

        await _corruptFailure(operation);
        await _wait(operation.settled);
        expect(h.transferred, isEmpty);
      });
    }

    test('real decoder is reusable after invalid data', () async {
      final h = _Harness(realEngine: true);
      final failed = h.start(Uint8List.fromList(ascii.encode(_private)));

      await _corruptFailure(failed);
      await _wait(failed.settled);

      final image = await h.success(h.start(_png()));
      expect(image.debugDisposed, isFalse);
      expect(h.bufferCalls, 2);
    });

    test('animated native codec is asked for only its first frame', () async {
      final h = _Harness(realEngine: true);
      final image = await h.success(h.start(_animatedGif()));

      expect(h.codecs.single.originalFrameCount, 2);
      expect(h.codecs.single.frameCalls, 1);
      expect(image.width, 1);
      expect(image.height, 1);

      final pixels = await _wait(
        image.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      expect(pixels, isNotNull);
      expect(
        [
          pixels!.getUint8(0),
          pixels.getUint8(1),
          pixels.getUint8(2),
          pixels.getUint8(3),
        ],
        [255, 0, 0, 255],
      );
    });
  });

  group('Input validation and ownership', () {
    for (final empty in [true, false]) {
      test(
        '${empty ? 'empty' : 'oversized'} data invokes no factory',
        () async {
          final h = _Harness();
          final bytes = empty
              ? Uint8List(0)
              : Uint8List(ProfileImageDecoder.maxEncodedBytes + 1);

          final operation = h.start(bytes);

          await _failure(
            operation,
            empty
                ? ProfileImageDecodeFailure.emptyData
                : ProfileImageDecodeFailure.encodedTooLarge,
          );
          await _wait(operation.settled);

          expect(h.bufferCalls, 0);
          expect(h.descriptorCalls, 0);
          expect(h.buffers, isEmpty);
          expect(h.images, isEmpty);
        },
      );
    }

    test('input is snapshotted before caller mutation', () async {
      final h = _Harness();
      final gate = h.gate();
      h.bufferGate = gate;
      final input = _png();
      final expected = List<int>.from(input);

      final operation = h.start(input);

      input.fillRange(0, input.length, 0);
      await gate.reached;

      expect(h.inputs.single, orderedEquals(expected));
      expect(() => h.inputs.single[0] = 0, throwsUnsupportedError);

      gate.release();
      await h.success(operation);
    });

    test(
      'successful image and its clone have independent handle ownership',
      () async {
        final h = _Harness();
        final image = await h.success(h.start());
        final clone = image.clone();
        h.own(clone);

        h.decoder.dispose();

        expect(image.debugDisposed, isFalse);
        expect(clone.debugDisposed, isFalse);

        image.dispose();
        expect(image.debugDisposed, isTrue);
        expect(clone.debugDisposed, isFalse);

        clone.dispose();
        expect(clone.debugDisposed, isTrue);
      },
    );

    test('settled observers see completed cleanup', () async {
      final h = _Harness();
      final operation = h.start();

      final cleanupAtSettlement = operation.settled.then((_) {
        return h.buffers.every((buffer) => buffer.debugDisposed) &&
            h.descriptors.every((descriptor) => descriptor.disposeCalls == 1) &&
            h.codecs.every((codec) => codec.disposeCalls == 1);
      });

      final image = await h.success(operation);

      expect(await _wait(cleanupAtSettlement), isTrue);
      expect(image.debugDisposed, isFalse);
    });
  });

  group('Source policy before codec creation', () {
    for (final dimensions in [
      (0, 1),
      (1, 0),
      (-1, 1),
      (1, -1),
      (8193, 1),
      (1, 8193),
      (5000, 4001),
      (8192, 8192),
    ]) {
      test(
        'rejects metadata ${dimensions.$1}x${dimensions.$2} before codec',
        () async {
          final h = _Harness()
            ..sourceWidth = dimensions.$1
            ..sourceHeight = dimensions.$2;

          final operation = h.start();

          await _failure(
            operation,
            dimensions.$1 <= 0 || dimensions.$2 <= 0
                ? ProfileImageDecodeFailure.invalidImage
                : ProfileImageDecodeFailure.dimensionsTooLarge,
          );
          await _wait(operation.settled);

          expect(h.descriptors.single.instantiateCalls, 0);
          expect(h.codecs, isEmpty);
          expect(h.images, isEmpty);
          expect(h.buffers.single.debugDisposed, isTrue);
        },
      );
    }

    for (final shape in [
      (8192, 1, 512, 1),
      (1, 8192, 1, 512),
      (5000, 4000, 512, 410),
      (4000, 5000, 410, 512),
      (4000, 3000, 512, 384),
      (3000, 4000, 384, 512),
      (513, 513, 512, 512),
      (512, 256, 512, 256),
      (64, 32, 64, 32),
      (1, 1, 1, 1),
    ]) {
      test(
        'metadata ${shape.$1}x${shape.$2} requests ${shape.$3}x${shape.$4}',
        () async {
          final h = _Harness()
            ..sourceWidth = shape.$1
            ..sourceHeight = shape.$2;

          final image = await h.success(h.start());
          final descriptor = h.descriptors.single;

          expect(descriptor.requestedWidth, shape.$3);
          expect(descriptor.requestedHeight, shape.$4);
          expect(descriptor.requestedFormat, ui.TargetPixelFormat.dontCare);
          expect(image.width, shape.$3);
          expect(image.height, shape.$4);
          expect(image.width, lessThanOrEqualTo(shape.$1));
          expect(image.height, lessThanOrEqualTo(shape.$2));
          expect(h.codecs.single.frameCalls, 1);
        },
      );
    }

    test(
      'unexpected oversized output is disposed rather than transferred',
      () async {
        final h = _Harness()
          ..sourceWidth = 512
          ..sourceHeight = 512
          ..outputWidth = 513;

        final operation = h.start();

        await _failure(operation, ProfileImageDecodeFailure.decodeFailed);
        await _wait(operation.settled);

        expect(h.transferred, isEmpty);
        expect(h.images.single.debugDisposed, isTrue);
      },
    );
  });

  group('Cancellation and disposal at asynchronous boundaries', () {
    for (final stage in ['buffer', 'descriptor', 'codec', 'frame']) {
      for (final dispose in [false, true]) {
        test(
          '${dispose ? 'dispose' : 'cancel'} while $stage is pending',
          () async {
            final h = _Harness();
            final gate = h.gate();

            switch (stage) {
              case 'buffer':
                h.bufferGate = gate;
                break;
              case 'descriptor':
                h.descriptorGate = gate;
                break;
              case 'codec':
                h.codecGate = gate;
                break;
              case 'frame':
                h.frameGate = gate;
                break;
            }

            final operation = h.start();
            var settled = false;
            final settlement = operation.settled.then((_) {
              settled = true;
            });

            await gate.reached;

            if (dispose) {
              h.decoder.dispose();
              h.decoder.dispose();
            } else {
              operation.cancel();
              operation.cancel();
            }

            await _failure(
              operation,
              dispose
                  ? ProfileImageDecodeFailure.disposed
                  : ProfileImageDecodeFailure.cancelled,
            );

            expect(settled, isFalse);
            expect(h.buffers.single.debugDisposed, isFalse);

            final callsBefore = h.bufferCalls;
            final rejected = h.start();

            await _failure(
              rejected,
              dispose
                  ? ProfileImageDecodeFailure.disposed
                  : ProfileImageDecodeFailure.busy,
            );
            await _wait(rejected.settled);
            expect(h.bufferCalls, callsBefore);

            gate.release();
            await _wait(settlement);

            expect(settled, isTrue);
            expect(h.transferred, isEmpty);
            h.expectReleasedEngineHandles();

            if (stage == 'buffer') {
              expect(h.descriptorCalls, 0);
            }
            if (stage == 'descriptor') {
              expect(h.descriptors.single.instantiateCalls, 0);
            }
            if (stage == 'codec') {
              expect(h.codecs.single.frameCalls, 0);
            }
            if (stage == 'frame') {
              expect(h.codecs.single.frameCalls, 1);
              expect(h.images.single.debugDisposed, isTrue);
            }

            if (!dispose) {
              final next = await h.success(h.start());
              expect(next.debugDisposed, isFalse);
            }
          },
        );
      }
    }

    test(
      'cancelled native failure remains cancelled and is fully observed',
      () async {
        final h = _Harness();
        final gate = h.gate();
        h.bufferGate = gate;
        h.bufferError = StateError(_private);

        final operation = h.start();
        await gate.reached;

        operation.cancel();
        await _failure(operation, ProfileImageDecodeFailure.cancelled);

        gate.release();
        await _wait(operation.settled);

        expect(h.buffers, isEmpty);
        expect(h.descriptorCalls, 0);

        h.bufferError = null;
        await h.success(h.start());
      },
    );

    test(
      'old completed handle cannot cancel newer pending operation',
      () async {
        final h = _Harness();
        final old = h.start();
        final originalImage = await h.success(old);

        final gate = h.gate();
        h.bufferGate = gate;
        final current = h.start();
        await gate.reached;

        old.cancel();
        old.cancel();

        expect(originalImage.debugDisposed, isFalse);

        gate.release();
        final currentImage = await h.success(current);

        expect(currentImage.debugDisposed, isFalse);
        expect(identical(originalImage, currentImage), isFalse);
      },
    );

    test('old cancelled handle cannot cancel newer operation', () async {
      final h = _Harness();
      final firstGate = h.gate();
      h.bufferGate = firstGate;

      final old = h.start();
      await firstGate.reached;
      old.cancel();

      await _failure(old, ProfileImageDecodeFailure.cancelled);
      firstGate.release();
      await _wait(old.settled);

      final nextGate = h.gate();
      h.bufferGate = nextGate;
      final current = h.start();
      await nextGate.reached;

      old.cancel();

      nextGate.release();
      await h.success(current);
    });

    test('first cancellation remains first after decoder disposal', () async {
      final h = _Harness();
      final gate = h.gate();
      h.bufferGate = gate;

      final operation = h.start();
      await gate.reached;

      operation.cancel();
      h.decoder.dispose();

      await _failure(operation, ProfileImageDecodeFailure.cancelled);

      gate.release();
      await _wait(operation.settled);
    });

    test(
      'disposal rejects new operations without invoking factories',
      () async {
        final h = _Harness();
        h.decoder.dispose();
        h.decoder.dispose();

        final operation = h.start();

        await _failure(operation, ProfileImageDecodeFailure.disposed);
        await _wait(operation.settled);

        expect(h.bufferCalls, 0);
        expect(h.descriptorCalls, 0);
      },
    );

    test(
      'duplicate decode is busy until the first operation settles',
      () async {
        final h = _Harness();
        final gate = h.gate();
        h.bufferGate = gate;
        final first = h.start();

        await gate.reached;

        final second = h.start();
        await _failure(second, ProfileImageDecodeFailure.busy);
        await _wait(second.settled);
        expect(h.bufferCalls, 1);

        gate.release();
        await h.success(first);

        await h.success(h.start());
        expect(h.bufferCalls, 2);
      },
    );
  });

  group('Failures, cleanup and reentrancy', () {
    for (final stage in ['buffer', 'descriptor', 'codec', 'frame']) {
      test(
        '$stage failure is sanitized and does not poison normal reuse',
        () async {
          final h = _Harness();
          final error = StateError(_private);

          switch (stage) {
            case 'buffer':
              h.bufferError = error;
              break;
            case 'descriptor':
              h.descriptorError = error;
              break;
            case 'codec':
              h.codecError = error;
              break;
            case 'frame':
              h.frameError = error;
              break;
          }

          final operation = h.start();

          await _failure(
            operation,
            stage == 'descriptor'
                ? ProfileImageDecodeFailure.invalidImage
                : ProfileImageDecodeFailure.decodeFailed,
          );
          await _wait(operation.settled);

          h.bufferError = null;
          h.descriptorError = null;
          h.codecError = null;
          h.frameError = null;

          final image = await h.success(h.start());
          expect(image.debugDisposed, isFalse);
        },
      );
    }

    for (final resource in ['codec', 'descriptor', 'both']) {
      test('$resource cleanup failure still attempts other cleanup', () async {
        final h = _Harness()
          ..failCodecDispose = resource != 'descriptor'
          ..failDescriptorDispose = resource != 'codec';

        final operation = h.start();

        await _failure(operation, ProfileImageDecodeFailure.unavailable);
        await _wait(operation.settled);

        expect(h.codecs.single.disposeCalls, 1);
        expect(h.descriptors.single.disposeCalls, 1);
        expect(h.buffers.single.debugDisposed, isTrue);
        expect(h.images.single.debugDisposed, isTrue);
        expect(h.transferred, isEmpty);

        final callsBefore = h.bufferCalls;
        final rejected = h.start();

        await _failure(rejected, ProfileImageDecodeFailure.unavailable);
        await _wait(rejected.settled);

        expect(h.bufferCalls, callsBefore);
      });
    }

    test(
      'cleanup failure does not replace an earlier decoding failure',
      () async {
        final h = _Harness()
          ..frameError = StateError(_private)
          ..failCodecDispose = true;

        final operation = h.start();

        await _failure(operation, ProfileImageDecodeFailure.decodeFailed);
        await _wait(operation.settled);

        expect(h.descriptors.single.disposeCalls, 1);
        expect(h.buffers.single.debugDisposed, isTrue);

        final rejected = h.start();
        await _failure(rejected, ProfileImageDecodeFailure.unavailable);
        await _wait(rejected.settled);
      },
    );

    test('cleanup failure does not replace an earlier cancellation', () async {
      final h = _Harness()..failCodecDispose = true;
      final gate = h.gate();
      h.frameGate = gate;

      final operation = h.start();
      await gate.reached;

      operation.cancel();
      await _failure(operation, ProfileImageDecodeFailure.cancelled);

      gate.release();
      await _wait(operation.settled);

      expect(h.images.single.debugDisposed, isTrue);
      expect(h.buffers.single.debugDisposed, isTrue);

      final rejected = h.start();
      await _failure(rejected, ProfileImageDecodeFailure.unavailable);
      await _wait(rejected.settled);
    });

    for (final dispose in [false, true]) {
      test(
        '${dispose ? 'dispose' : 'cancel'} reentrantly during cleanup',
        () async {
          final h = _Harness();
          late final ProfileImageDecodeOperation operation;

          h.onCodecDispose = () {
            if (dispose) {
              h.decoder.dispose();
            } else {
              operation.cancel();
            }
          };

          operation = h.start();

          await _failure(
            operation,
            dispose
                ? ProfileImageDecodeFailure.disposed
                : ProfileImageDecodeFailure.cancelled,
          );
          await _wait(operation.settled);

          expect(h.transferred, isEmpty);
          expect(h.images.single.debugDisposed, isTrue);
          h.expectReleasedEngineHandles();
        },
      );
    }

    test(
      'settled does not complete inside resource disposal callbacks',
      () async {
        final h = _Harness();
        var settled = false;
        final observed = <bool>[];

        h.onCodecDispose = () => observed.add(settled);
        h.onDescriptorDispose = () => observed.add(settled);

        final operation = h.start();
        final settlement = operation.settled.then((_) {
          settled = true;
        });

        await h.success(operation);
        await _wait(settlement);

        expect(observed, [false, false]);
        expect(settled, isTrue);
      },
    );

    for (final category in ProfileImageDecodeFailure.values) {
      test('${category.name} diagnostics contain only safe public text', () {
        _expectSanitized(ProfileImageDecodeException(category));
      });
    }
  });
}
