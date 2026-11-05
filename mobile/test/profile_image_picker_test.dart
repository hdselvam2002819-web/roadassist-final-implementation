import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:roadassist_mobile/services/profile_image_picker.dart';

const _limit = Duration(seconds: 5);
const _private = 'fictional-private-picker-marker';
const _fakePath = '/fictional/private/$_private/photo.png';

Future<T> _wait<T>(Future<T> work) => work.timeout(_limit);

Future<void> _observe(Future<dynamic> work) {
  return work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
}

/// An event-queue checkpoint, not a timed sleep.
///
/// Fake native operations complete through Completers/microtasks only.
/// This lets their already-scheduled adapter continuations finish before
/// assertions about releasing the adapter's busy guard.
Future<void> _settleCompletedFutures() {
  return Future<void>(() {}).timeout(_limit);
}

void _complete(Completer<void> completion) {
  if (!completion.isCompleted) {
    completion.complete();
  }
}

void _expectSanitized(ProfileImagePickException error) {
  final text = '${error.userMessage}\n$error';

  expect(error.userMessage, isNotEmpty);
  expect(text, isNot(contains(_private)));
  expect(text, isNot(contains(_fakePath)));
  expect(text, isNot(contains('PlatformException')));
  expect(text, isNot(contains('StateError')));
}

Future<ProfileImagePickException> _failure(
  Future<SelectedProfileImage?> work,
  ProfileImagePickFailure category,
) {
  return work
      .then<ProfileImagePickException>(
        (_) => throw TestFailure('Expected a sanitized picker failure.'),
        onError: (Object error, StackTrace _) {
          expect(error, isA<ProfileImagePickException>());

          final result = error as ProfileImagePickException;
          expect(result.category, category);
          _expectSanitized(result);
          return result;
        },
      )
      .timeout(_limit);
}

Future<SelectedProfileImage> _selected(
  ProfileImagePickOperation operation,
) async {
  final result = await _wait(operation.result);
  expect(result, isNotNull);
  return result!;
}

/// Every pending fake operation has a fallback released during teardown.
class _Reply<T> {
  _Reply(this.fallback) {
    unawaited(_observe(_completion.future));
  }

  final T fallback;
  final _completion = Completer<T>();

  /// Completed by the fake picker when its native-facing Future finishes.
  final finished = Completer<void>();

  Future<T> get future => _completion.future;

  void complete(T value) => _completion.complete(value);

  void fail(Object error) {
    _completion.completeError(error, StackTrace.current);
  }

  void release() {
    if (!_completion.isCompleted) {
      _completion.complete(fallback);
    }
  }
}

class _PickCall {
  _PickCall({
    required this.source,
    required this.maxWidth,
    required this.maxHeight,
    required this.imageQuality,
    required this.preferredCameraDevice,
    required this.requestFullMetadata,
  });

  final ImageSource source;
  final double? maxWidth;
  final double? maxHeight;
  final int? imageQuality;
  final CameraDevice preferredCameraDevice;
  final bool requestFullMetadata;
}

class _FakePicker extends ImagePicker {
  final picks = Queue<_Reply<XFile?>>();
  final recoveries = Queue<_Reply<LostDataResponse>>();
  final calls = <_PickCall>[];

  int recoveryCalls = 0;
  int unexpectedCalls = 0;
  int outstanding = 0;
  int maxOutstanding = 0;

  Future<T> _deliver<T>(_Reply<T> reply) {
    outstanding++;
    if (outstanding > maxOutstanding) {
      maxOutstanding = outstanding;
    }

    return reply.future.whenComplete(() {
      outstanding--;
      _complete(reply.finished);
    });
  }

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) {
    calls.add(
      _PickCall(
        source: source,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        imageQuality: imageQuality,
        preferredCameraDevice: preferredCameraDevice,
        requestFullMetadata: requestFullMetadata,
      ),
    );

    if (picks.isEmpty) {
      unexpectedCalls++;
      throw StateError('Unconfigured fake picker call: $_private');
    }

    return _deliver(picks.removeFirst());
  }

  @override
  Future<LostDataResponse> retrieveLostData() {
    recoveryCalls++;

    if (recoveries.isEmpty) {
      unexpectedCalls++;
      throw StateError('Unconfigured fake recovery call: $_private');
    }

    return _deliver(recoveries.removeFirst());
  }
}

/// A real controlled stream, not a simulated production-state hook.
///
/// Delivery and cancellation signals come from actual stream operations.
/// No test waits for incidental StreamIterator pause callbacks.
class _Body extends Stream<Uint8List> {
  _Body({this.cancelError}) {
    _controller = StreamController<Uint8List>(
      sync: true,
      onListen: () => _complete(listened),
      onCancel: _onCancel,
    );
  }

  final Object? cancelError;
  late final StreamController<Uint8List> _controller;
  StreamSubscription<Uint8List>? _subscription;

  final listened = Completer<void>();
  final firstDelivered = Completer<void>();
  final cancelled = Completer<void>();

  int delivered = 0;
  int cancelCalls = 0;

  Future<void> _onCancel() async {
    cancelCalls++;
    _complete(cancelled);

    final error = cancelError;
    if (error != null) {
      throw error;
    }
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final subscription = _controller.stream.listen(
      (chunk) {
        delivered++;
        onData?.call(chunk);
        _complete(firstDelivered);
      },
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );

    _subscription = subscription;
    return subscription;
  }

  void add(Uint8List bytes) {
    if (!_controller.isClosed) {
      // Deliberately do not suppress adds merely because cancellation was
      // requested: the real subscription must prevent further delivery.
      _controller.add(bytes);
    }
  }

  void addError(Object error) {
    if (!_controller.isClosed) {
      _controller.addError(error, StackTrace.current);
    }
  }

  void end() {
    if (!_controller.isClosed) {
      unawaited(_observe(_controller.close()));
    }
  }

  Future<void> dispose() async {
    final subscription = _subscription;

    if (subscription != null) {
      await _wait(_observe(subscription.cancel()));
    }

    // An unlistened controller's close Future can remain pending until
    // listening starts. Observe it, but do not await that artificial case.
    end();
  }
}

/// Overrides every file API used by production.
///
/// The superclass only receives an unused fictional path. No real file is
/// opened or read.
class _FakeFile extends XFile {
  _FakeFile(
    this.data, {
    required this.suppliedName,
    this.suppliedMime,
    this.declaredLength,
    this.metadata,
    this.lengthError,
    this.openError,
    this.nameError,
    this.mimeError,
    this.body,
    this.forbidAccess = false,
  }) : super('unused-in-memory-picker-fixture');

  final Uint8List data;
  final String suppliedName;
  final String? suppliedMime;
  final int? declaredLength;
  final _Reply<int>? metadata;
  final Object? lengthError;
  final Object? openError;
  final Object? nameError;
  final Object? mimeError;
  final _Body? body;
  final bool forbidAccess;

  final accesses = <String>[];
  final lengthReached = Completer<void>();
  final opened = Completer<void>();

  int count(String operation) {
    return accesses.where((value) => value == operation).length;
  }

  void _touch(String operation) {
    accesses.add(operation);

    if (forbidAccess) {
      throw StateError('Recovered file must not be accessed: $_private');
    }
  }

  @override
  String get name {
    _touch('name');

    final error = nameError;
    if (error != null) {
      throw error;
    }

    return suppliedName;
  }

  @override
  String get path {
    _touch('path');
    return _fakePath;
  }

  @override
  String? get mimeType {
    _touch('mime');

    final error = mimeError;
    if (error != null) {
      throw error;
    }

    return suppliedMime;
  }

  @override
  Future<int> length() {
    _touch('length');
    _complete(lengthReached);

    final error = lengthError;
    if (error != null) {
      return Future<int>.error(error);
    }

    return metadata?.future ?? Future<int>.value(declaredLength ?? data.length);
  }

  @override
  Stream<Uint8List> openRead([int? start, int? end]) {
    _touch('open');
    _complete(opened);

    final error = openError;
    if (error != null) {
      throw error;
    }

    return body ?? Stream<Uint8List>.value(data);
  }

  @override
  Future<Uint8List> readAsBytes() {
    _touch('readAsBytes');
    throw StateError('Unbounded whole-file reading is forbidden: $_private');
  }
}

class _Harness {
  _Harness({bool isAndroid = true}) {
    adapter = ProfileImagePicker(picker: native, isAndroid: isAndroid);
    addTearDown(close);
  }

  final native = _FakePicker();
  late final ProfileImagePicker adapter;

  final files = <_FakeFile>[];
  final bodies = <_Body>[];
  final _release = <void Function()>[];
  final _observed = <Future<void>>[];

  bool _closed = false;

  _Reply<XFile?> nextPick() {
    final reply = _Reply<XFile?>(null);
    native.picks.add(reply);
    _release.add(reply.release);
    return reply;
  }

  _Reply<LostDataResponse> nextRecovery() {
    final reply = _Reply<LostDataResponse>(LostDataResponse.empty());
    native.recoveries.add(reply);
    _release.add(reply.release);
    return reply;
  }

  _Reply<int> pendingLength(int fallback) {
    final reply = _Reply<int>(fallback);
    _release.add(reply.release);
    return reply;
  }

  _Body body({Object? cancelError}) {
    final result = _Body(cancelError: cancelError);
    bodies.add(result);
    return result;
  }

  _FakeFile file(
    Uint8List bytes, {
    String name = '$_private.png',
    String? mime,
    int? declaredLength,
    _Reply<int>? metadata,
    Object? lengthError,
    Object? openError,
    Object? nameError,
    Object? mimeError,
    _Body? body,
    bool forbidAccess = false,
  }) {
    final result = _FakeFile(
      bytes,
      suppliedName: name,
      suppliedMime: mime,
      declaredLength: declaredLength,
      metadata: metadata,
      lengthError: lengthError,
      openError: openError,
      nameError: nameError,
      mimeError: mimeError,
      body: body,
      forbidAccess: forbidAccess,
    );
    files.add(result);
    return result;
  }

  ProfileImagePickOperation start() {
    final operation = adapter.pickFromGallery();
    _observed.add(_observe(operation.result.timeout(_limit)));
    return operation;
  }

  ProfileImagePickOperation choose(_FakeFile file) {
    nextPick().complete(file);
    return start();
  }

  Future<InterruptedImageSelectionOutcome> recover() {
    final work = adapter.discardInterruptedSelection();
    _observed.add(_observe(work.timeout(_limit)));
    return work;
  }

  Future<void> nativeSettled<T>(_Reply<T> reply) async {
    await _wait(reply.finished.future);
    await _settleCompletedFutures();
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    adapter.dispose();

    for (final release in _release) {
      release();
    }

    await _settleCompletedFutures();

    for (final body in bodies) {
      await body.dispose();
    }

    await _wait(Future.wait<void>(_observed));
    await _settleCompletedFutures();

    expect(native.unexpectedCalls, 0);
    expect(native.outstanding, 0);
    expect(native.maxOutstanding, lessThanOrEqualTo(1));

    for (final call in native.calls) {
      expect(call.source, ImageSource.gallery);
      expect(call.requestFullMetadata, isFalse);
      expect(call.maxWidth, isNull);
      expect(call.maxHeight, isNull);
      expect(call.imageQuality, isNull);
    }

    for (final file in files) {
      expect(file.count('path'), 0);
      expect(file.count('readAsBytes'), 0);
    }
  }
}

class _ImageCase {
  const _ImageCase(this.extension, this.format, this.makeBytes);

  final String extension;
  final ProfileImageFormat format;
  final Uint8List Function() makeBytes;
}

// Pure in-memory image fixtures, following the established loader tests.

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
  final encodedType = ascii.encode(type);
  output
    ..add(_uint32(data.length))
    ..add(encodedType)
    ..add(data)
    ..add(_uint32(_crc32(encodedType, data)));
}

/// Valid one-pixel PNG. Optional size padding is a framed ancillary chunk.
Uint8List _png({int? targetSize}) {
  final header = ByteData(13)
    ..setUint32(0, 1)
    ..setUint32(4, 1)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  final compressed = ZLibEncoder().convert([0, 0x40, 0x80, 0xA0, 0xFF]);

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
    throw ArgumentError('Requested fixture size is too small.');
  }

  final result = build(padding);
  if (result.length != targetSize) {
    throw StateError('Incorrect fixture size.');
  }
  return result;
}

/// Minimal baseline grayscale JPEG, matching the existing loader fixture.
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

void main() {
  final imageCases = [
    _ImageCase('jpg', ProfileImageFormat.jpeg, _jpeg),
    _ImageCase('jpeg', ProfileImageFormat.jpeg, _jpeg),
    _ImageCase('png', ProfileImageFormat.png, () => _png()),
    _ImageCase('webp', ProfileImageFormat.webp, _webp),
  ];

  group('Valid selections and gallery arguments', () {
    for (final image in imageCases) {
      for (final uppercase in [false, true]) {
        test('accepts ${uppercase ? 'uppercase' : 'lowercase'} '
            '${image.extension}', () async {
          final h = _Harness();
          final bytes = image.makeBytes();
          final extension = uppercase
              ? image.extension.toUpperCase()
              : image.extension;
          final file = h.file(
            bytes,
            name: '$_private.$extension',
            mime: image.format.mimeType,
          );

          final selected = await _selected(h.choose(file));

          expect(selected.format, image.format);
          expect(selected.format.mimeType, image.format.mimeType);
          expect(selected.fileName, 'profile_image.${image.format.extension}');
          expect(selected.fileName, isNot(contains(_private)));
          expect(selected.byteLength, bytes.length);
          expect(selected.bytes, orderedEquals(bytes));
          expect(
            file.accesses,
            orderedEquals(['name', 'length', 'open', 'mime']),
          );
          expect(h.native.calls, hasLength(1));
          expect(h.native.recoveryCalls, 0);
        });
      }

      test('${image.extension} accepts null Android MIME', () async {
        final h = _Harness();
        final bytes = image.makeBytes();

        final selected = await _selected(
          h.choose(h.file(bytes, name: '$_private.${image.extension}')),
        );

        expect(selected.bytes, orderedEquals(bytes));
        expect(selected.format, image.format);
      });
    }

    for (final mime in [
      '',
      '   ',
      'application/octet-stream',
      ' APPLICATION/OCTET-STREAM ; unused=value ',
      'IMAGE/PNG; charset=binary',
      'image/x-png',
    ]) {
      test('accepts compatible/generic MIME "$mime"', () async {
        final h = _Harness();
        final bytes = _png();

        final selected = await _selected(h.choose(h.file(bytes, mime: mime)));

        expect(selected.format, ProfileImageFormat.png);
        expect(selected.bytes, orderedEquals(bytes));
      });
    }

    for (final mime in ['image/jpg', 'image/pjpeg']) {
      test('accepts JPEG MIME alias $mime', () async {
        final h = _Harness();
        final bytes = _jpeg();

        final selected = await _selected(
          h.choose(h.file(bytes, name: '$_private.jpeg', mime: mime)),
        );

        expect(selected.format, ProfileImageFormat.jpeg);
        expect(selected.bytes, orderedEquals(bytes));
      });
    }

    test('JPEG permits harmless trailing bytes', () async {
      final h = _Harness();
      final bytes = Uint8List.fromList([
        ..._jpeg(),
        ...ascii.encode('harmless trailing fixture bytes'),
      ]);

      final selected = await _selected(
        h.choose(h.file(bytes, name: '$_private.jpg')),
      );

      expect(selected.bytes, orderedEquals(bytes));
    });

    test('supports sequential explicit selections', () async {
      final h = _Harness();

      final first = await _selected(h.choose(h.file(_png())));
      final second = await _selected(
        h.choose(h.file(_webp(), name: 'second.webp')),
      );

      expect(first.format, ProfileImageFormat.png);
      expect(second.format, ProfileImageFormat.webp);
      expect(h.native.calls, hasLength(2));
      expect(h.native.maxOutstanding, 1);
    });
  });

  group('Selected byte ownership', () {
    test('exposed list and buffer views cannot mutate bytes', () async {
      final h = _Harness();
      final bytes = _png();
      final selected = await _selected(h.choose(h.file(bytes)));
      final expected = List<int>.from(selected.bytes);

      expect(() => selected.bytes[0] = 0, throwsUnsupportedError);
      expect(
        () => selected.bytes.fillRange(0, selected.byteLength, 0),
        throwsUnsupportedError,
      );

      final bufferView = selected.bytes.buffer.asUint8List(
        selected.bytes.offsetInBytes,
        selected.byteLength,
      );
      expect(() => bufferView[0] = 0, throwsUnsupportedError);

      final byteData = selected.bytes.buffer.asByteData(
        selected.bytes.offsetInBytes,
        selected.byteLength,
      );
      expect(() => byteData.setUint8(0, 0), throwsUnsupportedError);

      expect(selected.bytes, orderedEquals(expected));
    });

    test(
      'source chunks can change after reading without changing result',
      () async {
        final h = _Harness();
        final bytes = _png();
        final expected = List<int>.from(bytes);
        final body = h.body();
        final operation = h.choose(h.file(bytes, body: body));

        await _wait(body.listened.future);
        body.add(Uint8List.sublistView(bytes, 0, 8));
        body.add(Uint8List.sublistView(bytes, 8));
        body.end();

        final selected = await _selected(operation);

        bytes.fillRange(0, bytes.length, 0);

        expect(selected.bytes, orderedEquals(expected));
        expect(body.delivered, 2);
      },
    );

    test(
      'completed selection survives adapter disposal as caller-owned data',
      () async {
        final h = _Harness();
        final bytes = _png();
        final selected = await _selected(h.choose(h.file(bytes)));

        h.adapter.dispose();

        expect(selected.bytes, orderedEquals(bytes));
        expect(selected.fileName, 'profile_image.png');
      },
    );
  });

  group('Filename and content rejection', () {
    final badNames = {
      'HEIC': '$_private.heic',
      'GIF': '$_private.gif',
      'missing extension': _private,
      'empty filename': '',
      'extension only': '.png',
      'trailing dot': '$_private.',
      'double extension': '$_private.png.exe',
      'forward slash': 'folder/$_private.png',
      'backslash': 'folder\\$_private.png',
      'control character': '$_private\n.png',
    };

    for (final entry in badNames.entries) {
      test('rejects ${entry.key} before metadata/streaming', () async {
        final h = _Harness();
        final file = h.file(_png(), name: entry.value);

        await _failure(
          h.choose(file).result,
          ProfileImagePickFailure.unsupportedImage,
        );

        expect(file.count('length'), 0);
        expect(file.count('open'), 0);
      });
    }

    final unsupportedContents = {
      'renamed GIF': base64Decode(
        'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==',
      ),
      'renamed HEIC-style container': Uint8List.fromList([
        0,
        0,
        0,
        24,
        ...ascii.encode('ftypheic'),
        ...List<int>.filled(12, 0),
      ]),
      'arbitrary bytes': Uint8List.fromList(ascii.encode('not an image')),
      'truncated PNG': Uint8List.sublistView(_png(), 0, 16),
    };

    for (final entry in unsupportedContents.entries) {
      test('rejects ${entry.key} despite PNG filename', () async {
        final h = _Harness();

        await _failure(
          h.choose(h.file(entry.value)).result,
          ProfileImagePickFailure.invalidImage,
        );
      });
    }

    test('PNG bytes with JPEG extension are rejected', () async {
      final h = _Harness();

      await _failure(
        h.choose(h.file(_png(), name: '$_private.jpg')).result,
        ProfileImagePickFailure.invalidImage,
      );
    });

    test('JPEG bytes with PNG extension are rejected', () async {
      final h = _Harness();

      await _failure(
        h.choose(h.file(_jpeg())).result,
        ProfileImagePickFailure.invalidImage,
      );
    });

    for (final mime in ['image/jpeg', 'image/webp']) {
      test('rejects PNG content/MIME conflict $mime', () async {
        final h = _Harness();

        await _failure(
          h.choose(h.file(_png(), mime: mime)).result,
          ProfileImagePickFailure.invalidImage,
        );
      });
    }

    for (final mime in ['image/gif', 'image/heic', 'text/plain']) {
      test('rejects explicit unsupported MIME $mime', () async {
        final h = _Harness();

        await _failure(
          h.choose(h.file(_png(), mime: mime)).result,
          ProfileImagePickFailure.unsupportedImage,
        );
      });
    }

    test('rejects control characters in MIME without leaking text', () async {
      final h = _Harness();

      await _failure(
        h.choose(h.file(_png(), mime: 'image/png\r\n$_private')).result,
        ProfileImagePickFailure.invalidImage,
      );
    });
  });

  group('File-size and bounded-stream validation', () {
    test('size limit matches the five-MiB contract', () {
      expect(ProfileImagePicker.maxImageBytes, 5 * 1024 * 1024);
    });

    for (final length in [0, -1]) {
      test('rejects declared length $length before opening stream', () async {
        final h = _Harness();
        final file = h.file(_png(), declaredLength: length);

        await _failure(
          h.choose(file).result,
          ProfileImagePickFailure.emptyImage,
        );

        expect(file.count('length'), 1);
        expect(file.count('open'), 0);
      });
    }

    test('rejects oversized metadata before opening stream', () async {
      final h = _Harness();
      final file = h.file(
        _png(),
        declaredLength: ProfileImagePicker.maxImageBytes + 1,
      );

      await _failure(h.choose(file).result, ProfileImagePickFailure.tooLarge);

      expect(file.count('length'), 1);
      expect(file.count('open'), 0);
    });

    test('accepts a correctly framed PNG at exactly five MiB', () async {
      final h = _Harness();
      final bytes = _png(targetSize: ProfileImagePicker.maxImageBytes);

      final selected = await _selected(h.choose(h.file(bytes)));

      expect(selected.byteLength, ProfileImagePicker.maxImageBytes);
      expect(selected.bytes, orderedEquals(bytes));
    });

    test(
      'rejects growth beyond preliminary length and cancels source',
      () async {
        final h = _Harness();
        final bytes = _png();
        final body = h.body();
        final file = h.file(bytes, body: body);
        final operation = h.choose(file);

        final checked = _failure(
          operation.result,
          ProfileImagePickFailure.fileChanged,
        );

        await _wait(body.listened.future);
        body.add(bytes);
        body.add(Uint8List(1));

        await checked;
        await _wait(body.cancelled.future);

        final delivered = body.delivered;
        body.add(Uint8List(1));

        expect(body.delivered, delivered);
        expect(body.cancelCalls, 1);
      },
    );

    test('rejects fewer bytes than preliminary length', () async {
      final h = _Harness();
      final bytes = _png();
      final file = h.file(bytes, declaredLength: bytes.length + 1);

      await _failure(
        h.choose(file).result,
        ProfileImagePickFailure.fileChanged,
      );
    });

    test('rejects an empty stream after non-empty metadata', () async {
      final h = _Harness();
      final file = h.file(Uint8List(0), declaredLength: 10);

      await _failure(
        h.choose(file).result,
        ProfileImagePickFailure.fileChanged,
      );
    });

    test(
      'streaming beyond five MiB cancels without further consumption',
      () async {
        final h = _Harness();
        final body = h.body();
        final file = h.file(
          _png(),
          declaredLength: ProfileImagePicker.maxImageBytes,
          body: body,
        );
        final operation = h.choose(file);

        final checked = _failure(
          operation.result,
          ProfileImagePickFailure.tooLarge,
        );

        await _wait(body.listened.future);
        body.add(Uint8List(ProfileImagePicker.maxImageBytes));
        body.add(Uint8List(1));

        await checked;
        await _wait(body.cancelled.future);

        final delivered = body.delivered;
        body.add(Uint8List(1));

        expect(body.delivered, delivered);
        expect(body.cancelCalls, 1);
      },
    );
  });

  group('Sanitized operational errors', () {
    final nativeFailures = [
      (
        'platform exception',
        PlatformException(
          code: 'photo_access_denied',
          message: _private,
          details: _fakePath,
        ),
        ProfileImagePickFailure.pickerFailed,
      ),
      (
        'already-active platform exception',
        PlatformException(code: 'already_active', message: _private),
        ProfileImagePickFailure.busy,
      ),
      (
        'missing plugin',
        MissingPluginException(_private),
        ProfileImagePickFailure.pickerUnavailable,
      ),
      (
        'unexpected native error',
        StateError('$_private $_fakePath'),
        ProfileImagePickFailure.pickerFailed,
      ),
    ];

    for (final entry in nativeFailures) {
      test('sanitizes ${entry.$1}', () async {
        final h = _Harness();
        h.nextPick().fail(entry.$2);

        await _failure(h.start().result, entry.$3);

        expect(h.native.calls, hasLength(1));
      });
    }

    for (final stage in ['name', 'length', 'open', 'mime']) {
      test('sanitizes $stage failure without leaking filename', () async {
        final h = _Harness();
        final error = StateError('$_private $_fakePath');
        final file = h.file(
          _png(),
          nameError: stage == 'name' ? error : null,
          lengthError: stage == 'length' ? error : null,
          openError: stage == 'open' ? error : null,
          mimeError: stage == 'mime' ? error : null,
        );

        await _failure(
          h.choose(file).result,
          ProfileImagePickFailure.unreadableImage,
        );

        if (stage == 'name' || stage == 'length') {
          expect(file.count('open'), 0);
        }
      });
    }

    test('sanitizes a stream error and cancels the subscription', () async {
      final h = _Harness();
      final body = h.body();
      final operation = h.choose(h.file(_png(), body: body));

      final checked = _failure(
        operation.result,
        ProfileImagePickFailure.unreadableImage,
      );

      await _wait(body.listened.future);
      body.addError(StateError('$_private $_fakePath'));

      await checked;
      await _wait(body.cancelled.future);
      expect(body.cancelCalls, 1);
    });

    for (final category in ProfileImagePickFailure.values) {
      test('${category.name} has safe public diagnostics', () {
        _expectSanitized(ProfileImagePickException(category));
      });
    }
  });

  group('Native cancellation and selection concurrency', () {
    test('native gallery cancellation returns null', () async {
      final h = _Harness();
      h.nextPick().complete(null);

      expect(await _wait(h.start().result), isNull);
      expect(h.native.calls, hasLength(1));
    });

    test('duplicate native selection does not open another picker', () async {
      final h = _Harness();
      final reply = h.nextPick();
      final first = h.start();

      await _failure(h.start().result, ProfileImagePickFailure.busy);

      expect(h.native.calls, hasLength(1));
      expect(h.native.outstanding, 1);

      reply.complete(h.file(_png()));
      await _selected(first);
      expect(h.native.maxOutstanding, 1);
    });

    for (final lateOutcome in ['success', 'cancel', 'error']) {
      test(
        'cancelled native operation retains busy guard until late $lateOutcome',
        () async {
          final h = _Harness();
          final reply = h.nextPick();
          final first = h.start();

          first.cancel();
          first.cancel();

          expect(await _wait(first.result), isNull);

          await _failure(h.start().result, ProfileImagePickFailure.busy);

          expect(h.native.calls, hasLength(1));
          expect(h.native.outstanding, 1);

          final lateFile = h.file(_png());

          switch (lateOutcome) {
            case 'success':
              reply.complete(lateFile);
              break;
            case 'cancel':
              reply.complete(null);
              break;
            case 'error':
              reply.fail(StateError('$_private $_fakePath'));
              break;
          }

          await h.nativeSettled(reply);

          expect(await _wait(first.result), isNull);
          expect(lateFile.accesses, isEmpty);

          final next = await _selected(h.choose(h.file(_png())));
          expect(next.format, ProfileImageFormat.png);
          expect(h.native.calls, hasLength(2));
        },
      );
    }

    test('old cancelled handle cannot cancel a newer pending picker', () async {
      final h = _Harness();
      final oldReply = h.nextPick();
      final oldOperation = h.start();

      oldOperation.cancel();
      expect(await _wait(oldOperation.result), isNull);

      oldReply.complete(null);
      await h.nativeSettled(oldReply);

      final nextReply = h.nextPick();
      final nextOperation = h.start();

      oldOperation.cancel();

      nextReply.complete(h.file(_webp(), name: 'new.webp'));
      final selected = await _selected(nextOperation);

      expect(selected.format, ProfileImageFormat.webp);
      expect(h.native.calls, hasLength(2));
    });

    test('old completed handle cannot cancel a newer pending picker', () async {
      final h = _Harness();
      final oldOperation = h.choose(h.file(_png()));
      await _selected(oldOperation);

      final reply = h.nextPick();
      final current = h.start();

      oldOperation.cancel();

      reply.complete(h.file(_png()));
      await _selected(current);
      expect(h.native.calls, hasLength(2));
    });

    test('duplicate selection during metadata wait is rejected', () async {
      final h = _Harness();
      final bytes = _png();
      final metadata = h.pendingLength(bytes.length);
      final file = h.file(bytes, metadata: metadata);
      final operation = h.choose(file);

      await _wait(file.lengthReached.future);

      await _failure(h.start().result, ProfileImagePickFailure.busy);

      expect(file.count('open'), 0);
      expect(h.native.calls, hasLength(1));

      metadata.complete(bytes.length);
      await _selected(operation);
    });

    for (final lateError in [false, true]) {
      test(
        'metadata cancellation ignores late ${lateError ? 'error' : 'length'}',
        () async {
          final h = _Harness();
          final bytes = _png();
          final metadata = h.pendingLength(bytes.length);
          final file = h.file(bytes, metadata: metadata);
          final operation = h.choose(file);

          await _wait(file.lengthReached.future);

          operation.cancel();
          expect(await _wait(operation.result), isNull);

          if (lateError) {
            metadata.fail(StateError('$_private $_fakePath'));
          } else {
            metadata.complete(bytes.length);
          }

          await _settleCompletedFutures();

          expect(file.count('open'), 0);
          await _selected(h.choose(h.file(_png())));
          expect(h.native.calls, hasLength(2));
        },
      );
    }
  });

  group('Cancellation during file streaming', () {
    test('cancellation after first chunk stops further consumption', () async {
      final h = _Harness();
      final bytes = _png();
      final body = h.body();
      final operation = h.choose(h.file(bytes, body: body));

      await _wait(body.listened.future);
      body.add(Uint8List.sublistView(bytes, 0, 8));
      await _wait(body.firstDelivered.future);

      operation.cancel();

      expect(await _wait(operation.result), isNull);
      await _wait(body.cancelled.future);

      final delivered = body.delivered;
      body.add(Uint8List.sublistView(bytes, 8));

      expect(body.delivered, delivered);
      expect(body.cancelCalls, 1);

      await _settleCompletedFutures();
      expect(body.delivered, delivered);
      expect(h.native.calls, hasLength(1));
    });

    test(
      'cancellation while waiting for first chunk closes the source',
      () async {
        final h = _Harness();
        final body = h.body();
        final operation = h.choose(h.file(_png(), body: body));

        await _wait(body.listened.future);

        operation.cancel();

        expect(await _wait(operation.result), isNull);
        await _wait(body.cancelled.future);

        body.add(_png());

        expect(body.delivered, 0);
        expect(body.cancelCalls, 1);
      },
    );

    test(
      'source cleanup failure cannot replace logical cancellation',
      () async {
        final h = _Harness();
        final body = h.body(cancelError: StateError('$_private $_fakePath'));
        final operation = h.choose(h.file(_png(), body: body));

        await _wait(body.listened.future);
        operation.cancel();

        expect(await _wait(operation.result), isNull);
        await _wait(body.cancelled.future);
        await _settleCompletedFutures();

        expect(body.cancelCalls, 1);
        await _selected(h.choose(h.file(_png())));
      },
    );

    test(
      'duplicate while streaming is rejected without disturbing upload data',
      () async {
        final h = _Harness();
        final bytes = _png();
        final body = h.body();
        final operation = h.choose(h.file(bytes, body: body));

        await _wait(body.listened.future);

        await _failure(h.start().result, ProfileImagePickFailure.busy);

        body.add(bytes);
        body.end();

        expect((await _selected(operation)).bytes, orderedEquals(bytes));
        expect(h.native.calls, hasLength(1));
      },
    );
  });

  group('Disposal', () {
    test('disposal is idempotent and prevents new picker operations', () async {
      final h = _Harness();

      h.adapter.dispose();
      h.adapter.dispose();

      await _failure(h.start().result, ProfileImagePickFailure.disposed);

      expect(h.native.calls, isEmpty);
      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.disposed,
      );
      expect(h.native.recoveryCalls, 0);
    });

    for (final lateError in [false, true]) {
      test(
        'disposal ignores late native ${lateError ? 'failure' : 'success'}',
        () async {
          final h = _Harness();
          final reply = h.nextPick();
          final operation = h.start();
          final file = h.file(_png());

          h.adapter.dispose();
          expect(await _wait(operation.result), isNull);

          if (lateError) {
            reply.fail(StateError('$_private $_fakePath'));
          } else {
            reply.complete(file);
          }

          await h.nativeSettled(reply);

          expect(file.accesses, isEmpty);
          expect(await _wait(operation.result), isNull);

          await _failure(h.start().result, ProfileImagePickFailure.disposed);
          expect(h.native.calls, hasLength(1));
        },
      );
    }

    test('disposal during metadata wait prevents file streaming', () async {
      final h = _Harness();
      final bytes = _png();
      final metadata = h.pendingLength(bytes.length);
      final file = h.file(bytes, metadata: metadata);
      final operation = h.choose(file);

      await _wait(file.lengthReached.future);
      h.adapter.dispose();

      expect(await _wait(operation.result), isNull);

      metadata.complete(bytes.length);
      await _settleCompletedFutures();

      expect(file.count('open'), 0);
    });

    test('disposal during streaming prevents late selection', () async {
      final h = _Harness();
      final bytes = _png();
      final body = h.body();
      final operation = h.choose(h.file(bytes, body: body));

      await _wait(body.listened.future);
      body.add(Uint8List.sublistView(bytes, 0, 8));
      await _wait(body.firstDelivered.future);

      h.adapter.dispose();

      expect(await _wait(operation.result), isNull);
      await _wait(body.cancelled.future);

      final delivered = body.delivered;
      body.add(Uint8List.sublistView(bytes, 8));
      body.end();

      expect(body.delivered, delivered);
      expect(body.cancelCalls, 1);
    });
  });

  group('Interrupted Android selection recovery', () {
    test('non-Android recovery never calls the platform API', () async {
      final h = _Harness(isAndroid: false);

      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.notApplicable,
      );
      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.notApplicable,
      );

      expect(h.native.recoveryCalls, 0);
      await _selected(h.choose(h.file(_png())));
    });

    test('empty Android recovery is called once and cached', () async {
      final h = _Harness();
      h.nextRecovery().complete(LostDataResponse.empty());

      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.nothingToDiscard,
      );
      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.nothingToDiscard,
      );

      expect(h.native.recoveryCalls, 1);
      expect(h.native.calls, isEmpty);
    });

    test('concurrent recovery callers share the same Future', () async {
      final h = _Harness();
      final reply = h.nextRecovery();

      final first = h.recover();
      final second = h.recover();

      expect(identical(first, second), isTrue);
      expect(h.native.recoveryCalls, 1);

      reply.complete(LostDataResponse.empty());

      expect(
        await _wait(first),
        InterruptedImageSelectionOutcome.nothingToDiscard,
      );
      expect(
        await _wait(second),
        InterruptedImageSelectionOutcome.nothingToDiscard,
      );
    });

    test('recovered files are discarded without accessing file APIs', () async {
      final h = _Harness();
      final first = h.file(_png(), forbidAccess: true);
      final second = h.file(_jpeg(), forbidAccess: true);

      h.nextRecovery().complete(
        LostDataResponse(
          file: second,
          files: [first, second],
          type: RetrieveType.image,
        ),
      );

      final outcome = await _wait(h.recover());

      expect(outcome, InterruptedImageSelectionOutcome.discarded);
      expect('$outcome', isNot(contains(_private)));
      expect(first.accesses, isEmpty);
      expect(second.accesses, isEmpty);
      expect(h.native.calls, isEmpty);

      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.discarded,
      );
      expect(h.native.recoveryCalls, 1);
    });

    test('cached picker exception is consumed as discarded data', () async {
      final h = _Harness();

      h.nextRecovery().complete(
        LostDataResponse(
          exception: PlatformException(
            code: 'interrupted',
            message: _private,
            details: _fakePath,
          ),
        ),
      );

      final outcome = await _wait(h.recover());

      expect(outcome, InterruptedImageSelectionOutcome.discarded);
      expect('$outcome', isNot(contains(_private)));

      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.discarded,
      );
      expect(h.native.recoveryCalls, 1);

      await _selected(h.choose(h.file(_png())));
    });

    for (final error in [
      PlatformException(code: 'failed', message: _private, details: _fakePath),
      StateError('$_private $_fakePath'),
    ]) {
      test(
        'recovery ${error.runtimeType} is sanitized and retryable',
        () async {
          final h = _Harness();
          h.nextRecovery().fail(error);

          final outcome = await _wait(h.recover());

          expect(outcome, InterruptedImageSelectionOutcome.failed);
          expect('$outcome', isNot(contains(_private)));

          await _failure(
            h.start().result,
            ProfileImagePickFailure.recoveryRequired,
          );
          expect(h.native.calls, isEmpty);

          h.nextRecovery().complete(LostDataResponse.empty());

          expect(
            await _wait(h.recover()),
            InterruptedImageSelectionOutcome.nothingToDiscard,
          );

          await _selected(h.choose(h.file(_png())));

          expect(h.native.recoveryCalls, 2);
          expect(h.native.calls, hasLength(1));
        },
      );
    }

    test('new selection is blocked during pending recovery', () async {
      final h = _Harness();
      final reply = h.nextRecovery();
      final recovery = h.recover();

      await _failure(h.start().result, ProfileImagePickFailure.busy);
      expect(h.native.calls, isEmpty);

      reply.complete(LostDataResponse.empty());
      await _wait(recovery);

      await _selected(h.choose(h.file(_png())));
      expect(h.native.maxOutstanding, 1);
    });

    test('recovery cannot race an active native gallery selection', () async {
      final h = _Harness();
      final reply = h.nextPick();
      final operation = h.start();

      expect(await _wait(h.recover()), InterruptedImageSelectionOutcome.busy);
      expect(h.native.recoveryCalls, 0);

      reply.complete(null);
      expect(await _wait(operation.result), isNull);

      h.nextRecovery().complete(LostDataResponse.empty());

      expect(
        await _wait(h.recover()),
        InterruptedImageSelectionOutcome.nothingToDiscard,
      );
      expect(h.native.recoveryCalls, 1);
    });

    test('recovery cannot race an active file stream', () async {
      final h = _Harness();
      final body = h.body();
      final operation = h.choose(h.file(_png(), body: body));

      await _wait(body.listened.future);

      expect(await _wait(h.recover()), InterruptedImageSelectionOutcome.busy);
      expect(h.native.recoveryCalls, 0);

      operation.cancel();
      expect(await _wait(operation.result), isNull);
      await _wait(body.cancelled.future);
    });

    for (final lateError in [false, true]) {
      test('disposal keeps recovery disposed after late '
          '${lateError ? 'failure' : 'files'}', () async {
        final h = _Harness();
        final reply = h.nextRecovery();
        final recovery = h.recover();
        final file = h.file(_png(), forbidAccess: true);

        h.adapter.dispose();

        expect(
          await _wait(recovery),
          InterruptedImageSelectionOutcome.disposed,
        );

        if (lateError) {
          reply.fail(StateError('$_private $_fakePath'));
        } else {
          reply.complete(
            LostDataResponse(
              file: file,
              files: [file],
              type: RetrieveType.image,
            ),
          );
        }

        await h.nativeSettled(reply);

        expect(
          await _wait(recovery),
          InterruptedImageSelectionOutcome.disposed,
        );
        expect(file.accesses, isEmpty);
        expect(h.native.recoveryCalls, 1);

        expect(
          await _wait(h.recover()),
          InterruptedImageSelectionOutcome.disposed,
        );

        await _failure(h.start().result, ProfileImagePickFailure.disposed);
        expect(h.native.calls, isEmpty);
      });
    }
  });
}
