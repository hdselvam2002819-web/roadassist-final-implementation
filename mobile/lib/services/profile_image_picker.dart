import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

enum ProfileImageFormat {
  jpeg,
  png,
  webp;

  String get extension => switch (this) {
    ProfileImageFormat.jpeg => 'jpg',
    ProfileImageFormat.png => 'png',
    ProfileImageFormat.webp => 'webp',
  };

  String get mimeType => switch (this) {
    ProfileImageFormat.jpeg => 'image/jpeg',
    ProfileImageFormat.png => 'image/png',
    ProfileImageFormat.webp => 'image/webp',
  };
}

enum ProfileImagePickFailure {
  busy,
  disposed,
  recoveryRequired,
  unsupportedImage,
  emptyImage,
  tooLarge,
  fileChanged,
  invalidImage,
  unreadableImage,
  pickerUnavailable,
  pickerFailed,
}

final class ProfileImagePickException implements Exception {
  const ProfileImagePickException(this.category);

  final ProfileImagePickFailure category;

  String get userMessage => switch (category) {
    ProfileImagePickFailure.busy =>
      'Another photo selection action is still finishing. Please wait.',
    ProfileImagePickFailure.disposed =>
      'Photo selection is no longer available.',
    ProfileImagePickFailure.recoveryRequired =>
      'Interrupted photo selection could not be cleared. '
          'Please retry photo recovery before choosing another photo.',
    ProfileImagePickFailure.unsupportedImage =>
      'Please choose a JPG, PNG, or WebP photo.',
    ProfileImagePickFailure.emptyImage =>
      'This photo is empty. Please choose another photo.',
    ProfileImagePickFailure.tooLarge =>
      'Please choose a photo no larger than 5 MiB.',
    ProfileImagePickFailure.fileChanged =>
      'The selected file changed while it was being read. '
          'Please choose it again.',
    ProfileImagePickFailure.invalidImage =>
      'This file does not appear to be a supported photo.',
    ProfileImagePickFailure.unreadableImage =>
      'The selected photo could not be read. Please choose another photo.',
    ProfileImagePickFailure.pickerUnavailable =>
      'Photo selection is unavailable on this device.',
    ProfileImagePickFailure.pickerFailed =>
      'The photo gallery could not complete the selection. Please try again.',
  };

  @override
  String toString() => 'ProfileImagePickException(${category.name})';
}

/// Contains no recovered files, paths, exception objects, or account data.
enum InterruptedImageSelectionOutcome {
  notApplicable,
  nothingToDiscard,
  discarded,
  busy,
  failed,
  disposed,
}

/// Owned encoded bytes for an unsaved preview and a later explicit upload.
///
/// Basic framing has been checked, but successful image decoding and safe
/// decoded dimensions must still be checked by the future Profile UI.
final class SelectedProfileImage {
  SelectedProfileImage._(Uint8List ownedBytes, this.format)
    : bytes = ownedBytes.asUnmodifiableView();

  /// Read-only bytes backed by a buffer allocated privately by this adapter.
  final Uint8List bytes;

  final ProfileImageFormat format;

  String get fileName => 'profile_image.${format.extension}';

  int get byteLength => bytes.lengthInBytes;
}

/// Cancellation belongs only to this operation.
///
/// Cancellation does not dismiss Android's native gallery. It prevents this
/// operation from returning a selection and stops adapter-owned file reading.
final class ProfileImagePickOperation {
  ProfileImagePickOperation._(this._work);

  final _PickWork _work;

  /// Null represents native cancellation or explicit logical cancellation.
  ///
  /// Selection failures complete with ProfileImagePickException.
  Future<SelectedProfileImage?> get result => _work.result;

  void cancel() => _work.cancel();
}

/// Account-agnostic gallery selection.
///
/// This class never uploads, accesses credentials, changes authentication,
/// publishes account state, navigates, or persists selected files.
final class ProfileImagePicker {
  ProfileImagePicker({ImagePicker? picker, bool? isAndroid})
    : _picker = picker ?? ImagePicker(),
      _isAndroid =
          isAndroid ??
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  static const int maxImageBytes = 5 * 1024 * 1024;

  final ImagePicker _picker;

  /// Optional constructor override permits deterministic platform tests.
  final bool _isAndroid;

  bool _disposed = false;
  _PickWork? _activePick;

  Completer<InterruptedImageSelectionOutcome>? _recoveryOperation;
  InterruptedImageSelectionOutcome? _completedRecovery;
  bool _recoveryFailed = false;

  /// Starts at most one selection per adapter instance.
  ///
  /// Rejected starts return an operation whose result contains a sanitized
  /// failure; they do not invoke the native picker.
  ProfileImagePickOperation pickFromGallery() {
    final work = _PickWork();
    final operation = ProfileImagePickOperation._(work);

    if (_disposed) {
      work.fail(
        const ProfileImagePickException(ProfileImagePickFailure.disposed),
      );
    } else if (_activePick != null || _recoveryOperation != null) {
      work.fail(const ProfileImagePickException(ProfileImagePickFailure.busy));
    } else if (_recoveryFailed) {
      work.fail(
        const ProfileImagePickException(
          ProfileImagePickFailure.recoveryRequired,
        ),
      );
    } else {
      // Establish ownership before invoking potentially synchronous fake
      // implementations or platform-channel work.
      _activePick = work;
      unawaited(_performPick(work));
    }

    return operation;
  }

  /// Consumes interrupted Android picker data without reading image bytes.
  ///
  /// Successful recovery is remembered for this adapter's lifetime.
  /// Concurrent callers share one recovery operation.
  /// A failed retrieval can be explicitly retried.
  ///
  /// Application startup must call this separately; pickFromGallery() does
  /// not silently perform recovery or infer ownership of interrupted files.
  Future<InterruptedImageSelectionOutcome> discardInterruptedSelection() {
    if (_disposed) {
      return Future.value(InterruptedImageSelectionOutcome.disposed);
    }

    if (!_isAndroid) {
      return Future.value(InterruptedImageSelectionOutcome.notApplicable);
    }

    final pending = _recoveryOperation;
    if (pending != null) {
      return pending.future;
    }

    final completed = _completedRecovery;
    if (completed != null) {
      return Future.value(completed);
    }

    if (_activePick != null) {
      return Future.value(InterruptedImageSelectionOutcome.busy);
    }

    final completion = Completer<InterruptedImageSelectionOutcome>();
    _recoveryOperation = completion;

    unawaited(_performRecovery(completion));

    return completion.future;
  }

  Future<void> _performPick(_PickWork work) async {
    try {
      // Deliberately do not race this native Future against cancellation.
      // The busy guard must remain until the actual picker call finishes.
      final file = await _openGallery();

      work.check();

      if (file == null) {
        work.succeed(null);
        return;
      }

      final format = _formatFromFileName(file.name);

      // Required preflight check: no file stream has been opened yet.
      final expectedLength = await work.waitFor(file.length());

      if (expectedLength <= 0) {
        throw const ProfileImagePickException(
          ProfileImagePickFailure.emptyImage,
        );
      }

      if (expectedLength > maxImageBytes) {
        throw const ProfileImagePickException(ProfileImagePickFailure.tooLarge);
      }

      final bytes = await _readBounded(file, expectedLength, work);

      work.check();

      if (!_hasPlausibleSignature(bytes, format)) {
        throw const ProfileImagePickException(
          ProfileImagePickFailure.invalidImage,
        );
      }

      _validateMime(file.mimeType, format);

      work.check();

      // The allocated buffer has never been exposed to the caller or to
      // the XFile. Only its read-only view leaves this adapter.
      work.succeed(SelectedProfileImage._(bytes, format));
    } on _PickCancelled {
      // cancel() already completed the public result with null.
    } on ProfileImagePickException catch (error) {
      work.fail(error);
    } catch (_) {
      // No raw file error, temporary path, or programming-error details
      // are retained or exposed through the public result.
      work.fail(
        const ProfileImagePickException(
          ProfileImagePickFailure.unreadableImage,
        ),
      );
    } finally {
      work.detachReader();

      if (identical(_activePick, work)) {
        _activePick = null;
      }
    }
  }

  Future<XFile?> _openGallery() async {
    try {
      return await _picker.pickImage(
        source: ImageSource.gallery,
        requestFullMetadata: false,
      );
    } on MissingPluginException {
      throw const ProfileImagePickException(
        ProfileImagePickFailure.pickerUnavailable,
      );
    } on PlatformException catch (error) {
      // Inspect only a known code. Never expose message/details.
      throw ProfileImagePickException(
        error.code == 'already_active'
            ? ProfileImagePickFailure.busy
            : ProfileImagePickFailure.pickerFailed,
      );
    } catch (_) {
      throw const ProfileImagePickException(
        ProfileImagePickFailure.pickerFailed,
      );
    }
  }

  Future<Uint8List> _readBounded(
    XFile file,
    int expectedLength,
    _PickWork work,
  ) async {
    work.check();

    // expectedLength has already been checked against maxImageBytes.
    // A fixed private buffer prevents unbounded accumulation if the file
    // grows after length() was called.
    final output = Uint8List(expectedLength);
    final iterator = StreamIterator<Uint8List>(file.openRead());
    var received = 0;

    try {
      work.attachReader(iterator);

      while (await work.waitFor(iterator.moveNext())) {
        work.check();

        final chunk = iterator.current;

        if (chunk.length > maxImageBytes - received) {
          throw const ProfileImagePickException(
            ProfileImagePickFailure.tooLarge,
          );
        }

        if (chunk.length > expectedLength - received) {
          throw const ProfileImagePickException(
            ProfileImagePickFailure.fileChanged,
          );
        }

        // Copy synchronously; do not retain adapter/file-owned chunks
        // which a source might subsequently reuse or mutate.
        output.setRange(received, received + chunk.length, chunk);
        received += chunk.length;
      }

      work.check();

      if (received != expectedLength) {
        throw const ProfileImagePickException(
          ProfileImagePickFailure.fileChanged,
        );
      }

      return output;
    } finally {
      work.releaseReader(iterator);
    }
  }

  Future<void> _performRecovery(
    Completer<InterruptedImageSelectionOutcome> completion,
  ) async {
    var outcome = InterruptedImageSelectionOutcome.failed;

    try {
      final response = await _picker.retrieveLostData();

      // Never inspect/read XFiles or retain raw cached exceptions.
      // A non-empty response is discarded regardless of whether it
      // represents recovered files or a previous picker failure.
      outcome = response.isEmpty
          ? InterruptedImageSelectionOutcome.nothingToDiscard
          : InterruptedImageSelectionOutcome.discarded;
    } catch (_) {
      outcome = InterruptedImageSelectionOutcome.failed;
    } finally {
      if (identical(_recoveryOperation, completion)) {
        _recoveryOperation = null;
      }
    }

    if (_disposed) {
      if (!completion.isCompleted) {
        completion.complete(InterruptedImageSelectionOutcome.disposed);
      }
      return;
    }

    if (outcome == InterruptedImageSelectionOutcome.failed) {
      _recoveryFailed = true;
    } else {
      _recoveryFailed = false;
      _completedRecovery = outcome;
    }

    if (!completion.isCompleted) {
      completion.complete(outcome);
    }
  }

  /// Idempotent logical disposal.
  ///
  /// Native picker/recovery Futures cannot be forcibly cancelled through
  /// image_picker. Their eventual completions remain observed and cannot
  /// publish a successful selection after disposal.
  void dispose() {
    if (_disposed) {
      return;
    }

    _disposed = true;
    _activePick?.cancel();

    final recovery = _recoveryOperation;
    if (recovery != null && !recovery.isCompleted) {
      recovery.complete(InterruptedImageSelectionOutcome.disposed);
    }
  }
}

final class _PickCancelled implements Exception {
  const _PickCancelled();
}

final class _PickWork {
  _PickWork() {
    // Keep late/unawaited failures observed without changing the error
    // delivered to callers who await result.
    _observe(_completion.future);
  }

  final _completion = Completer<SelectedProfileImage?>();
  final _cancelSignal = Completer<void>();

  StreamIterator<Uint8List>? _reader;

  Future<SelectedProfileImage?> get result => _completion.future;

  void check() {
    if (_cancelSignal.isCompleted) {
      throw const _PickCancelled();
    }
  }

  Future<T> waitFor<T>(Future<T> work) {
    // Future.any observes late failures from work even when cancellation
    // wins. It cannot physically abort XFile.length(), but file reading
    // is independently cancelled through the owned iterator.
    return Future.any<T>([
      work,
      _cancelSignal.future.then<T>((_) => throw const _PickCancelled()),
    ]).then<T>((value) {
      check();
      return value;
    });
  }

  void attachReader(StreamIterator<Uint8List> reader) {
    check();
    _reader = reader;
  }

  void releaseReader(StreamIterator<Uint8List> reader) {
    if (identical(_reader, reader)) {
      _reader = null;
    }

    _cancelIterator(reader);
  }

  void detachReader() {
    final reader = _reader;
    _reader = null;

    if (reader != null) {
      _cancelIterator(reader);
    }
  }

  void cancel() {
    // Cancelling an already-settled old handle has no effect.
    if (_completion.isCompleted) {
      return;
    }

    _cancelSignal.complete();
    detachReader();
    _completion.complete(null);
  }

  void succeed(SelectedProfileImage? image) {
    if (!_completion.isCompleted) {
      _completion.complete(image);
    }
  }

  void fail(ProfileImagePickException error) {
    if (!_completion.isCompleted) {
      _completion.completeError(error);
    }
  }
}

final _invalidFileNameCharacters = RegExp(r'[\x00-\x1F\x7F/\\]');
final _controlCharacters = RegExp(r'[\x00-\x1F\x7F]');

ProfileImageFormat _formatFromFileName(String fileName) {
  if (_invalidFileNameCharacters.hasMatch(fileName)) {
    throw const ProfileImagePickException(
      ProfileImagePickFailure.unsupportedImage,
    );
  }

  final name = fileName.trim();
  final separator = name.lastIndexOf('.');

  if (separator <= 0 || separator == name.length - 1) {
    throw const ProfileImagePickException(
      ProfileImagePickFailure.unsupportedImage,
    );
  }

  return switch (name.substring(separator + 1).toLowerCase()) {
    'jpg' || 'jpeg' => ProfileImageFormat.jpeg,
    'png' => ProfileImageFormat.png,
    'webp' => ProfileImageFormat.webp,
    _ => throw const ProfileImagePickException(
      ProfileImagePickFailure.unsupportedImage,
    ),
  };
}

void _validateMime(String? mimeType, ProfileImageFormat expected) {
  if (mimeType == null) {
    return;
  }

  if (_controlCharacters.hasMatch(mimeType)) {
    throw const ProfileImagePickException(ProfileImagePickFailure.invalidImage);
  }

  final mime = mimeType.split(';').first.trim().toLowerCase();

  // Missing/generic metadata is not proof of format. Signature checking
  // has already been performed against the filename classification.
  if (mime.isEmpty || mime == 'application/octet-stream') {
    return;
  }

  final actual = switch (mime) {
    'image/jpeg' || 'image/jpg' || 'image/pjpeg' => ProfileImageFormat.jpeg,
    'image/png' || 'image/x-png' => ProfileImageFormat.png,
    'image/webp' => ProfileImageFormat.webp,
    _ => null,
  };

  if (actual == null) {
    throw const ProfileImagePickException(
      ProfileImagePickFailure.unsupportedImage,
    );
  }

  if (actual != expected) {
    throw const ProfileImagePickException(ProfileImagePickFailure.invalidImage);
  }
}

/// Preliminary framing only; not a complete decoder or pixel-safety check.
bool _hasPlausibleSignature(Uint8List bytes, ProfileImageFormat format) {
  return switch (format) {
    ProfileImageFormat.jpeg => _plausibleJpeg(bytes),
    ProfileImageFormat.png => _plausiblePng(bytes),
    ProfileImageFormat.webp => _plausibleWebp(bytes),
  };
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

  if (marker == 0x01) {
    return true;
  }

  if (offset + 2 >= bytes.length) {
    return false;
  }

  final length = (bytes[offset + 1] << 8) | bytes[offset + 2];

  // Do not require EOI at physical end-of-file: valid decoders may
  // tolerate harmless trailing bytes.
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

void _cancelIterator(StreamIterator<Uint8List> iterator) {
  try {
    // StreamIterator detaches its listener synchronously. Observe any
    // asynchronous source-cleanup failure without exposing raw details.
    _observe(iterator.cancel());
  } catch (_) {
    // Cleanup must not replace the selected sanitized outcome.
  }
}

void _observe(Future<dynamic> work) {
  unawaited(work.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
}
