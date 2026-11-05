import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;

typedef ProfileImageBufferFactory = Future<ui.ImmutableBuffer> Function(
  Uint8List encoded,
);

typedef ProfileImageDescriptorFactory = Future<ui.ImageDescriptor> Function(
  ui.ImmutableBuffer buffer,
);

enum ProfileImageDecodeFailure {
  emptyData,
  encodedTooLarge,
  invalidImage,
  dimensionsTooLarge,
  decodeFailed,
  cancelled,
  disposed,
  busy,
  unavailable,
  unsupportedPlatform,
}

final class ProfileImageDecodeException implements Exception {
  const ProfileImageDecodeException(this.category);

  final ProfileImageDecodeFailure category;

  String get userMessage => switch (category) {
    ProfileImageDecodeFailure.emptyData =>
      'This photo is empty. Please choose another photo.',
    ProfileImageDecodeFailure.encodedTooLarge =>
      'Please choose a photo no larger than 5 MiB.',
    ProfileImageDecodeFailure.invalidImage =>
      'This photo could not be read as an image.',
    ProfileImageDecodeFailure.dimensionsTooLarge =>
      'This photo has too many pixels. Please choose a smaller photo.',
    ProfileImageDecodeFailure.decodeFailed =>
      'This photo could not be displayed. Please choose another photo.',
    ProfileImageDecodeFailure.cancelled => 'Photo preparation was cancelled.',
    ProfileImageDecodeFailure.disposed =>
      'Photo preparation is no longer available.',
    ProfileImageDecodeFailure.busy =>
      'Another photo is still being prepared. Please wait.',
    ProfileImageDecodeFailure.unavailable =>
      'Photo preparation is unavailable. '
          'Please restart the app before trying again.',
    ProfileImageDecodeFailure.unsupportedPlatform =>
      'Photo preparation is not supported on this platform.',
  };

  @override
  String toString() => 'ProfileImageDecodeException(${category.name})';
}

/// One decoder-owned operation.
///
/// Cancellation affects only this operation. It cannot retract an image
/// whose result has already completed successfully.
final class ProfileImageDecodeOperation {
  ProfileImageDecodeOperation._(this._work);

  final _DecodeWork _work;

  /// On success, ownership of this image handle transfers to the caller.
  ///
  /// The caller must eventually call image.dispose(), including when its
  /// account/screen ownership check rejects the successful result.
  Future<ui.Image> get result => _work.result;

  /// Completes after the native operation returns and cleanup attempts end.
  ///
  /// This does not turn a failed result into success or guarantee release
  /// of resources whose engine dispose() method itself failed.
  ///
  /// It may remain pending if an outstanding native Future never returns.
  Future<void> get settled => _work.settled;

  void cancel() {
    _work.fail(
      const ProfileImageDecodeException(ProfileImageDecodeFailure.cancelled),
    );
  }
}

/// Bounded, account-agnostic native image decoding.
///
/// No networking, file access, credentials, upload, authentication state,
/// application-level image cache, or automatic retry.
///
/// At most one native operation runs per instance. Reuse the instance;
/// do not construct replacements to evade the busy guard.
///
/// Factory overrides are trusted test infrastructure. Each must transfer
/// ownership of a fresh resource to this decoder and must not reuse or
/// independently dispose that resource.
final class ProfileImageDecoder {
  ProfileImageDecoder({
    ProfileImageBufferFactory? createBuffer,
    ProfileImageDescriptorFactory? createDescriptor,
  }) : _createBuffer = createBuffer ?? ui.ImmutableBuffer.fromUint8List,
       _createDescriptor = createDescriptor ?? ui.ImageDescriptor.encoded;

  static const int maxEncodedBytes = 5 * 1024 * 1024;
  static const int maxSourceWidth = 8192;
  static const int maxSourceHeight = 8192;
  static const int maxSourcePixels = 20000000;
  static const int maxPreviewEdge = 512;

  final ProfileImageBufferFactory _createBuffer;
  final ProfileImageDescriptorFactory _createDescriptor;

  bool _disposed = false;
  bool _cleanupFaulted = false;
  _DecodeWork? _active;

  ProfileImageDecodeOperation decode(Uint8List encoded) {
    final work = _DecodeWork();
    final operation = ProfileImageDecodeOperation._(work);

    ProfileImageDecodeFailure? rejection;

    if (_disposed) {
      rejection = ProfileImageDecodeFailure.disposed;
    } else if (_cleanupFaulted) {
      rejection = ProfileImageDecodeFailure.unavailable;
    } else if (_active != null) {
      rejection = ProfileImageDecodeFailure.busy;
    } else if (encoded.isEmpty) {
      rejection = ProfileImageDecodeFailure.emptyData;
    } else if (encoded.lengthInBytes > maxEncodedBytes) {
      rejection = ProfileImageDecodeFailure.encodedTooLarge;
    } else if (kIsWeb) {
      // Encoded ImageDescriptor dimensions are not supported by this
      // installed API on web. Do not bypass the dimension policy.
      rejection = ProfileImageDecodeFailure.unsupportedPlatform;
    }

    if (rejection != null) {
      work.fail(ProfileImageDecodeException(rejection));
      work.finish();
      return operation;
    }

    // Install ownership before invoking any potentially reentrant factory.
    _active = work;

    try {
      // Snapshot before the first await. Caller mutation must not change
      // the data inspected/decoded by an outstanding operation.
      final snapshot = Uint8List.fromList(encoded).asUnmodifiableView();
      unawaited(_run(work, snapshot));
    } catch (_) {
      work.fail(
        const ProfileImageDecodeException(
          ProfileImageDecodeFailure.decodeFailed,
        ),
      );

      if (identical(_active, work)) {
        _active = null;
      }
      work.finish();
    }

    return operation;
  }

  Future<void> _run(_DecodeWork work, Uint8List encoded) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? ownedImage;

    var stage = _DecodeStage.buffer;

    try {
      work.check();

      buffer = await _createBuffer(encoded);
      work.check();

      stage = _DecodeStage.descriptor;
      descriptor = await _createDescriptor(buffer);
      work.check();

      final sourceWidth = descriptor.width;
      final sourceHeight = descriptor.height;

      _validateSourceDimensions(sourceWidth, sourceHeight);
      final target = _previewSize(sourceWidth, sourceHeight);

      work.check();

      stage = _DecodeStage.codec;
      codec = await descriptor.instantiateCodec(
        targetWidth: target.width,
        targetHeight: target.height,
      );
      work.check();

      stage = _DecodeStage.frame;

      // Exactly one frame, including for animated images.
      final frame = await codec.getNextFrame();
      ownedImage = frame.image;

      work.check();

      // Never publish an unexpectedly unbounded result.
      if (ownedImage.width != target.width ||
          ownedImage.height != target.height) {
        throw const ProfileImageDecodeException(
          ProfileImageDecodeFailure.decodeFailed,
        );
      }

      work.check();
    } on ProfileImageDecodeException catch (error) {
      work.fail(error);
    } catch (_) {
      // Do not retain raw engine exceptions, input bytes or diagnostics.
      work.fail(
        ProfileImageDecodeException(
          stage == _DecodeStage.descriptor
              ? ProfileImageDecodeFailure.invalidImage
              : ProfileImageDecodeFailure.decodeFailed,
        ),
      );
    } finally {
      // Awaited native work has returned before resources in use are
      // released. Each disposal is attempted independently.
      final codecReleased = _tryDispose(codec?.dispose);
      final descriptorReleased = _tryDispose(descriptor?.dispose);
      final bufferReleased = _tryDispose(buffer?.dispose);

      if (!codecReleased || !descriptorReleased || !bufferReleased) {
        // Do not repeatedly decode after an uncertain resource release.
        _cleanupFaulted = true;
        work.fail(
          const ProfileImageDecodeException(
            ProfileImageDecodeFailure.unavailable,
          ),
        );
      }

      if (_disposed) {
        work.fail(
          const ProfileImageDecodeException(ProfileImageDecodeFailure.disposed),
        );
      } else if (!identical(_active, work)) {
        work.fail(
          const ProfileImageDecodeException(
            ProfileImageDecodeFailure.cancelled,
          ),
        );
      }

      if (!work.isCompleted) {
        final image = ownedImage;

        if (image == null) {
          work.fail(
            const ProfileImageDecodeException(
              ProfileImageDecodeFailure.decodeFailed,
            ),
          );
        } else {
          // No await between the final ownership decision and transfer.
          work.succeed(image);
          ownedImage = null;
        }
      }

      // Non-null means ownership was not transferred to the caller.
      // This includes a frame delivered after cancellation/disposal.
      if (!_tryDispose(ownedImage?.dispose)) {
        _cleanupFaulted = true;
        work.fail(
          const ProfileImageDecodeException(
            ProfileImageDecodeFailure.unavailable,
          ),
        );
      }

      if (identical(_active, work)) {
        _active = null;
      }

      work.finish();
    }
  }

  /// Invalidates pending results without prematurely disposing resources
  /// that an outstanding native Future may still be using.
  ///
  /// Previously returned successful image handles remain caller-owned.
  void dispose() {
    if (_disposed) {
      return;
    }

    _disposed = true;
    _active?.fail(
      const ProfileImageDecodeException(ProfileImageDecodeFailure.disposed),
    );
  }
}

enum _DecodeStage { buffer, descriptor, codec, frame }

final class _DecodeWork {
  _DecodeWork() {
    // Observe errors even if a UI attaches its own result handler later.
    // This does not change the result seen by callers.
    unawaited(
      _completion.future.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  final _completion = Completer<ui.Image>();
  final _settled = Completer<void>();

  ProfileImageDecodeException? _failure;

  Future<ui.Image> get result => _completion.future;
  Future<void> get settled => _settled.future;
  bool get isCompleted => _completion.isCompleted;

  void check() {
    final failure = _failure;
    if (failure != null) {
      throw failure;
    }
  }

  void fail(ProfileImageDecodeException error) {
    if (_completion.isCompleted) {
      return;
    }

    // Preserve the first terminal outcome. Cleanup failure or later
    // disposal must not replace an earlier cancellation/decoding failure.
    _failure = error;
    _completion.completeError(error);
  }

  void succeed(ui.Image image) {
    if (!_completion.isCompleted) {
      _completion.complete(image);
    }
  }

  void finish() {
    if (!_settled.isCompleted) {
      _settled.complete();
    }
  }
}

void _validateSourceDimensions(int width, int height) {
  if (width <= 0 || height <= 0) {
    throw const ProfileImageDecodeException(
      ProfileImageDecodeFailure.invalidImage,
    );
  }

  if (width > ProfileImageDecoder.maxSourceWidth ||
      height > ProfileImageDecoder.maxSourceHeight ||
      width * height > ProfileImageDecoder.maxSourcePixels) {
    throw const ProfileImageDecodeException(
      ProfileImageDecodeFailure.dimensionsTooLarge,
    );
  }
}

({int width, int height}) _previewSize(int width, int height) {
  final longest = width > height ? width : height;

  if (longest <= ProfileImageDecoder.maxPreviewEdge) {
    return (width: width, height: height);
  }

  final scale = ProfileImageDecoder.maxPreviewEdge / longest;

  // Explicit positive dimensions avoid zero-sized inferred targets for
  // very thin images. Integer pixels require normal rounding.
  final targetWidth = (width * scale)
      .round()
      .clamp(1, ProfileImageDecoder.maxPreviewEdge)
      .toInt();

  final targetHeight = (height * scale)
      .round()
      .clamp(1, ProfileImageDecoder.maxPreviewEdge)
      .toInt();

  return (width: targetWidth, height: targetHeight);
}

bool _tryDispose(void Function()? release) {
  if (release == null) {
    return true;
  }

  try {
    release();
    return true;
  } catch (_) {
    // Never expose engine assertions, exceptions or resource details.
    return false;
  }
}
