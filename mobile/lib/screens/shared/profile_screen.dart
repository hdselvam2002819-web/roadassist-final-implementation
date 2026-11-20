import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'account_editing_screen.dart';
import '../../services/profile_image_decoder.dart';
import '../../services/profile_image_loader.dart';
import '../../services/profile_image_picker.dart';
import '../../services/profile_service.dart';
import '../../state/session_controller.dart';

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({
    required this.scope,
    this.onLogout,
    this.logoutEnabled = true,
    super.key,
  });

  final ProfileAccountScope scope;
  // The owning authenticated shell retains control of secure logout.
  // An absent callback means standalone Profile widgets show no logout.
  final VoidCallback? onLogout;
  final bool logoutEnabled;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

/// UI-operation ownership only; never contains authentication credentials.
class _PhotoWork {
  _PhotoWork(this.scope, {this.selecting = false});

  final ProfileAccountScope scope;
  final bool selecting;
  final cancellation = CancelToken();

  void cancel() {
    if (!cancellation.isCancelled) {
      cancellation.cancel();
    }
  }

  /// Stop waiting without cancelling application-owned native recovery.
  Future<T> wait<T>(Future<T> future) {
    return Future.any<T>([
      future,
      cancellation.whenCancel.then<T>((_) => throw const _ObsoletePhotoWork()),
    ]);
  }
}

class _ObsoletePhotoWork implements Exception {
  const _ObsoletePhotoWork();
}

class _ProfileScreenState extends State<ProfileScreen>
    with WidgetsBindingObserver {
  SessionController? _session;
  ProfileImagePicker? _picker;
  ProfileImageLoader? _loader;

  // Fixed, separate decoding lanes for the accepted avatar and local preview.
  // Neither decoder is recreated to bypass outstanding native work.
  final _avatarDecoder = ProfileImageDecoder();
  final _previewDecoder = ProfileImageDecoder();

  ProfileImageDecodeOperation? _avatarDecode;
  ProfileImageDecodeOperation? _previewDecode;
  ProfileImagePickOperation? _pick;

  _PhotoWork? _avatarWork;
  _PhotoWork? _action;

  ui.Image? _avatarImage;
  ui.Image? _previewImage;
  SelectedProfileImage? _draft;

  int? _seenRevision;
  String? _seenUrl;
  int? _draftRevision;
  int? _removalRevision;

  bool _closed = false;
  bool _syncScheduled = false;
  bool _profileReadScheduled = false;
  bool _appInForeground = true;
  bool _avatarLoading = false;
  bool _recoveryRequired = false;
  bool _needsReload = false;

  String? _busyLabel;
  String? _avatarError;
  String? _error;
  String? _notice;

  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _feedbackSnackBar;

  bool get _current =>
      mounted &&
      !_closed &&
      _session?.isProfileAccountScopeCurrent(widget.scope) == true;

  bool get _idle =>
      _current &&
      _action == null &&
      !_session!.isUpdatingProfileImage &&
      !_session!.isReloadingProfile;

  bool get _mustReload => _needsReload || _session?.profileImageError != null;

  bool _owns(_PhotoWork work, {bool avatar = false}) {
    if (!_current ||
        !identical(work.scope, widget.scope) ||
        work.cancellation.isCancelled ||
        !identical(avatar ? _avatarWork : _action, work)) {
      return false;
    }

    return !avatar ||
        (_seenRevision == _session!.acceptedProfilePhotoRevision &&
            _seenUrl == _session!.currentUser?.profileImage);
  }

  void _requireOwner(_PhotoWork work, {bool avatar = false}) {
    if (!_owns(work, avatar: avatar)) {
      throw const _ObsoletePhotoWork();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (_appInForeground) {
      _scheduleAutomaticProfileRead();
    }
  }

  // The Profile tab is short-lived and disposed when the user leaves it.
  // Refresh once on entry or app resume; never poll continuously, interrupt
  // an unsaved draft, or automatically reconcile an uncertain photo write.
  void _scheduleAutomaticProfileRead() {
    if (_closed || !mounted || _profileReadScheduled) {
      return;
    }

    _profileReadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _profileReadScheduled = false;
      if (!_current ||
          !_appInForeground ||
          !_idle ||
          _mustReload ||
          _draft != null ||
          _removalRevision != null ||
          _recoveryRequired ||
          !_session!.canReloadProfile) {
        return;
      }
      unawaited(_reloadProfile(automatic: true));
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (_session != null) {
      return;
    }

    _session = context.read<SessionController>();
    _picker = context.read<ProfileImagePicker>();

    final service = context.read<ProfileService>();
    _loader = ProfileImageLoader(resolveUrl: service.resolveProfileImageUrl);

    _session!.addListener(_onSessionChanged);
    _schedulePhotoSync();
    _scheduleAutomaticProfileRead();
  }

  @override
  void didUpdateWidget(covariant ProfileScreen oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.scope, widget.scope)) {
      _invalidateLocalWork();
      _schedulePhotoSync();
      _scheduleAutomaticProfileRead();
    }
  }

  void _onSessionChanged() {
    if (!_current) {
      _invalidateLocalWork();
      return;
    }

    if (_seenRevision != _session!.acceptedProfilePhotoRevision ||
        _seenUrl != _session!.currentUser?.profileImage) {
      // Cancel obsolete downloads immediately, before deferred UI work.
      _stopAvatar();
      _removalRevision = null;
      _schedulePhotoSync();
    }
  }

  void _schedulePhotoSync() {
    if (_closed || !mounted || _syncScheduled) {
      return;
    }

    _syncScheduled = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;

      if (!_current) {
        return;
      }

      if (_seenRevision != _session!.acceptedProfilePhotoRevision ||
          _seenUrl != _session!.currentUser?.profileImage) {
        _startAvatar();
      }

      setState(() {});
    });
  }

  void _replaceAvatar(ui.Image? next) {
    final previous = _avatarImage;
    _avatarImage = next;
    previous?.dispose();
  }

  void _clearDraft() {
    _draft = null;
    _draftRevision = null;

    final previous = _previewImage;
    _previewImage = null;
    previous?.dispose();
  }

  void _stopAvatar() {
    _avatarWork?.cancel();
    _avatarWork = null;
    _avatarDecode?.cancel();

    _replaceAvatar(null);
    _avatarLoading = false;
  }

  void _invalidateLocalWork() {
    final feedback = _feedbackSnackBar;
    _feedbackSnackBar = null;

    if (feedback != null) {
      try {
        feedback.close();
      } catch (error) {
        // An expired Snackbar must not interrupt photo cleanup.
        assert(() {
          debugPrint(
            'Profile feedback cleanup diagnostic: '
            'type=${error.runtimeType}',
          );
          return true;
        }());
      }
    }

    _stopAvatar();

    _action?.cancel();
    _action = null;

    _pick?.cancel();
    _pick = null;
    _previewDecode?.cancel();

    _clearDraft();

    _seenRevision = null;
    _seenUrl = null;
    _removalRevision = null;
    _busyLabel = null;
    _avatarError = null;
    _error = null;
    _notice = null;
    _needsReload = false;
    _recoveryRequired = false;
  }

  void _startAvatar() {
    _stopAvatar();

    _seenRevision = _session!.acceptedProfilePhotoRevision;
    _seenUrl = _session!.currentUser!.profileImage;
    _avatarError = null;

    final url = _seenUrl;

    if (url == null || url.isEmpty) {
      return;
    }

    final work = _PhotoWork(widget.scope);
    _avatarWork = work;
    _avatarLoading = true;

    unawaited(_loadAvatar(work, url));
  }

  Future<ui.Image> _decode(
    Uint8List bytes,
    _PhotoWork work, {
    required bool avatar,
  }) async {
    final previous = avatar ? _avatarDecode : _previewDecode;

    // Cancellation does not prove that native decoding has stopped.
    if (previous != null) {
      await work.wait(previous.settled);
    }

    _requireOwner(work, avatar: avatar);

    final operation = (avatar ? _avatarDecoder : _previewDecoder).decode(bytes);

    if (avatar) {
      _avatarDecode = operation;
    } else {
      _previewDecode = operation;
    }

    try {
      return await operation.result;
    } finally {
      // Retain the operation until actual native cleanup settles.
      unawaited(
        operation.settled.then<void>((_) {
          if (avatar && identical(_avatarDecode, operation)) {
            _avatarDecode = null;
          } else if (!avatar && identical(_previewDecode, operation)) {
            _previewDecode = null;
          }
        }),
      );
    }
  }

  Future<void> _loadAvatar(_PhotoWork work, String url) async {
    ui.Image? ownedImage;

    try {
      final bytes = await _loader!.load(url, cancelToken: work.cancellation);

      _requireOwner(work, avatar: true);

      if (bytes == null) {
        throw const ProfileImageLoadException(
          ProfileImageLoadFailure.invalidImage,
        );
      }

      ownedImage = await _decode(bytes, work, avatar: true);
      _requireOwner(work, avatar: true);

      _replaceAvatar(ownedImage);
      ownedImage = null;
    } on _ObsoletePhotoWork {
      // Another scope or accepted photo owns the UI.
    } on ProfileImageLoadException catch (error) {
      if (_owns(work, avatar: true)) {
        _avatarError = error.userMessage;
      }
    } on ProfileImageDecodeException catch (error) {
      if (_owns(work, avatar: true)) {
        _avatarError = error.userMessage;
      }
    } catch (_) {
      if (_owns(work, avatar: true)) {
        _avatarError = 'Your photo could not be displayed. Please try again.';
      }
    } finally {
      ownedImage?.dispose();

      if (_owns(work, avatar: true)) {
        setState(() {
          _avatarWork = null;
          _avatarLoading = false;
        });
      }
    }
  }

  void _retryAvatar() {
    if (!_idle || _avatarError == null) {
      return;
    }

    setState(_startAvatar);
  }

  _PhotoWork? _beginAction(String label, {bool selecting = false}) {
    if (!_idle) {
      return null;
    }

    final work = _PhotoWork(widget.scope, selecting: selecting);

    setState(() {
      _action = work;
      _busyLabel = label;
      _removalRevision = null;
      _error = null;
      _notice = null;
    });

    return work;
  }

  void _endAction(_PhotoWork work) {
    if (_owns(work)) {
      setState(() {
        _action = null;
        _busyLabel = null;
      });
    }
  }

  Future<bool> _preparePicker(_PhotoWork work) async {
    final outcome = await work.wait(_picker!.discardInterruptedSelection());

    _requireOwner(work);

    if (outcome == InterruptedImageSelectionOutcome.notApplicable ||
        outcome == InterruptedImageSelectionOutcome.nothingToDiscard ||
        outcome == InterruptedImageSelectionOutcome.discarded) {
      _recoveryRequired = false;
      return true;
    }

    _recoveryRequired = true;
    _error = outcome == InterruptedImageSelectionOutcome.busy
        ? 'Another photo selection is still finishing. Please wait and retry.'
        : 'Photo selection could not be prepared. Tap Retry photo recovery.';

    return false;
  }

  Future<void> _retryRecovery() async {
    final work = _beginAction('Preparing photo selection…');
    if (work == null) {
      return;
    }

    try {
      if (await _preparePicker(work)) {
        _showTemporaryMessage('Photo selection is ready.');
      }
    } on _ObsoletePhotoWork {
      // No publication into another account session.
    } catch (_) {
      if (_owns(work)) {
        _recoveryRequired = true;
        _error = 'Photo recovery failed. Please retry.';
      }
    } finally {
      _endAction(work);
    }
  }

  Future<void> _choosePhoto() async {
    if (!_idle ||
        _mustReload ||
        _draft != null ||
        !_session!.canMutateProfileImage) {
      return;
    }

    final work = _beginAction('Preparing photo selection…', selecting: true);
    if (work == null) {
      return;
    }

    ui.Image? ownedImage;

    try {
      if (!await _preparePicker(work)) {
        return;
      }

      _requireOwner(work);

      setState(() {
        _busyLabel = 'Waiting for photo selection…';
      });

      final operation = _picker!.pickFromGallery();
      _pick = operation;

      final selected = await operation.result;
      _requireOwner(work);

      if (selected == null) {
        return;
      }

      setState(() {
        _busyLabel = 'Preparing preview…';
      });

      ownedImage = await _decode(selected.bytes, work, avatar: false);
      _requireOwner(work);

      _clearDraft();
      _draft = selected;
      _draftRevision = _session!.acceptedProfilePhotoRevision;
      _previewImage = ownedImage;
      ownedImage = null;

      _notice = 'Preview only. Tap Save photo to upload, or Cancel.';
    } on _ObsoletePhotoWork {
      // Cancelled, disposed, or superseded.
    } on ProfileImagePickException catch (error) {
      if (_owns(work)) {
        _recoveryRequired =
            error.category == ProfileImagePickFailure.recoveryRequired;
        _error = error.userMessage;
      }
    } on ProfileImageDecodeException catch (error) {
      if (_owns(work)) {
        _error = error.userMessage;
      }
    } catch (_) {
      if (_owns(work)) {
        _error = 'The photo could not be prepared. Please choose it again.';
      }
    } finally {
      ownedImage?.dispose();

      if (_owns(work)) {
        _pick = null;
      }

      _endAction(work);
    }
  }

  void _cancelPreview() {
    if (!_current ||
        (_action != null && !_action!.selecting) ||
        _session!.isUpdatingProfileImage ||
        _session!.isReloadingProfile) {
      return;
    }

    _action?.cancel();
    _action = null;
    _pick?.cancel();
    _pick = null;
    _previewDecode?.cancel();

    setState(() {
      _clearDraft();
      _busyLabel = null;
      _error = null;
      _notice = null;
    });

    _showTemporaryMessage('Photo selection cancelled.');
  }

  String _mutationFailure() {
    return switch (_session!.profileImageError?.statusCode) {
      400 =>
        'The photo was rejected. Use a valid JPG, PNG, or WebP image '
            'no larger than approximately 5 MB.',
      401 =>
        'The photo action was not authorized and was not retried. '
            'Use Check saved profile before trying again.',
      403 => 'You do not have permission to change this photo.',
      429 => 'Too many requests. Wait, then check your saved profile.',
      _ =>
        'The photo change was not confirmed. '
            'Use Check saved profile before making another change.',
    };
  }

  Future<void> _savePhoto() async {
    final selected = _draft;

    if (!_idle ||
        selected == null ||
        _mustReload ||
        _draftRevision != _session!.acceptedProfilePhotoRevision ||
        !_session!.canMutateProfileImage) {
      return;
    }

    final work = _beginAction('Saving photo…');
    if (work == null) {
      return;
    }

    try {
      // No await between the ownership check and controller invocation.
      _requireOwner(work);

      final accepted = await _session!.uploadProfileImage(
        bytes: selected.bytes,
        fileName: selected.fileName,
      );

      _requireOwner(work);

      if (accepted) {
        _clearDraft();
        _needsReload = false;
        _showTemporaryMessage('Photo saved successfully.');
      } else {
        _needsReload = true;
        _error = _mutationFailure();
      }
    } on _ObsoletePhotoWork {
      // The controller independently guards account publication.
    } catch (_) {
      if (_owns(work)) {
        _needsReload = true;
        _error =
            'The photo change was not confirmed. Check your saved profile '
            'before trying again.';
      }
    } finally {
      _endAction(work);
    }
  }

  void _askToRemove() {
    if (!_idle ||
        _mustReload ||
        _draft != null ||
        !_session!.canMutateProfileImage ||
        (_session!.currentUser!.profileImage?.isEmpty ?? true)) {
      return;
    }

    setState(() {
      _removalRevision = _session!.acceptedProfilePhotoRevision;
      _error = null;
      _notice = null;
    });
  }

  Future<void> _removePhoto() async {
    final confirmedRevision = _removalRevision;

    if (!_idle ||
        confirmedRevision == null ||
        _mustReload ||
        !_session!.canMutateProfileImage) {
      return;
    }

    if (confirmedRevision != _session!.acceptedProfilePhotoRevision) {
      setState(() {
        _removalRevision = null;
        _notice = 'Your profile changed. Review the photo before removing it.';
      });
      return;
    }

    final work = _beginAction('Removing photo…');
    if (work == null) {
      return;
    }

    try {
      _requireOwner(work);
      final accepted = await _session!.removeProfileImage();
      _requireOwner(work);

      if (accepted) {
        _needsReload = false;
        _showTemporaryMessage('Photo removed successfully.');
      } else {
        _needsReload = true;
        _error = _mutationFailure();
      }
    } on _ObsoletePhotoWork {
      // Never update a newer account.
    } catch (_) {
      if (_owns(work)) {
        _needsReload = true;
        _error =
            'Removal was not confirmed. Check your saved profile '
            'before trying again.';
      }
    } finally {
      _endAction(work);
    }
  }

  Future<void> _reloadProfile({bool automatic = false}) async {
    if (!_idle || !_session!.canReloadProfile) {
      return;
    }

    // Automatic reads must never discard user work, clear an uncertain-write
    // gate, or interfere with native image-picker recovery.
    if (automatic &&
        (!_appInForeground ||
            _mustReload ||
            _draft != null ||
            _removalRevision != null ||
            _recoveryRequired)) {
      return;
    }

    final work = _beginAction('Checking saved profile…');
    if (work == null) {
      return;
    }

    // Only an explicit user-initiated recovery check may discard an
    // unconfirmed draft. Reads never repeat an upload or removal request.
    if (!automatic) {
      _clearDraft();
    }

    try {
      final accepted = await _session!.reloadProfile(scope: work.scope);
      _requireOwner(work);

      if (accepted) {
        _needsReload = false;
        if (!automatic) {
          _showTemporaryMessage('Saved profile checked successfully.');
        }
      } else {
        _needsReload = true;
        _error =
            _session!.profileReloadError?.userMessage ??
            'Your profile could not be checked. '
                'Check your connection and try again.';
      }
    } on _ObsoletePhotoWork {
      // Reload may legitimately change the accepted role and scope.
    } catch (_) {
      if (_owns(work)) {
        _needsReload = true;
        _error = 'Your profile could not be checked safely. Please retry.';
      }
    } finally {
      _endAction(work);
    }
  }

  void _showTemporaryMessage(String message) {
    if (!_current) {
      return;
    }

    var stage = 'lookup';

    try {
      final messenger = ScaffoldMessenger.maybeOf(context);

      if (messenger == null || !messenger.mounted) {
        _notice = message;
        return;
      }

      stage = 'remove';
      messenger.removeCurrentSnackBar();

      stage = 'show';
      final controller = messenger.showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
        ),
      );

      _feedbackSnackBar = controller;

      unawaited(
        controller.closed.then<void>((_) {
          if (identical(_feedbackSnackBar, controller)) {
            _feedbackSnackBar = null;
          }
        }),
      );
    } catch (error) {
      // Feedback failure must not change a successful API result.
      assert(() {
        debugPrint(
          'Profile feedback diagnostic: '
          'stage=$stage; type=${error.runtimeType}',
        );
        return true;
      }());

      if (_current) {
        _notice = message;
      }
    }
  }

  Widget _button(
    String label,
    String id,
    VoidCallback? onPressed, {
    bool primary = false,
  }) {
    const minimumSize = Size(0, 52);
    const padding = EdgeInsets.symmetric(horizontal: 8, vertical: 14);

    if (primary) {
      return FilledButton(
        key: Key(id),
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          minimumSize: minimumSize,
          padding: padding,
        ),
        child: Text(label, softWrap: true, textAlign: TextAlign.center),
      );
    }

    return OutlinedButton(
      key: Key(id),
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        minimumSize: minimumSize,
        padding: padding,
      ),
      child: Text(label, softWrap: true),
    );
  }

  Widget _card(BuildContext context, List<Widget> children) {
    final colors = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _photoCard(BuildContext context) {
    final session = _session!;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final hasDraft = _draft != null;
    final hasSavedPhoto =
        session.currentUser!.profileImage?.isNotEmpty ?? false;
    final draftChanged =
        hasDraft && _draftRevision != session.acceptedProfilePhotoRevision;

    final avatarIsCurrent =
        _seenRevision == session.acceptedProfilePhotoRevision &&
        _seenUrl == session.currentUser!.profileImage;

    final image = _previewImage ?? (avatarIsCurrent ? _avatarImage : null);

    final canChange =
        _idle &&
        !_mustReload &&
        _removalRevision == null &&
        session.canMutateProfileImage;

    final caption = hasDraft
        ? 'Unsaved preview'
        : _mustReload
        ? 'Last confirmed photo'
        : hasSavedPhoto
        ? 'Current Photo'
        : 'No profile photo';

    final feedbackError =
        _error ??
        ((_action == null && session.profileImageError != null)
            ? _mutationFailure()
            : null);

    return _card(context, [
      Center(
        child: Semantics(
          image: true,
          label: image == null ? 'Profile photo placeholder' : caption,
          child: ExcludeSemantics(
            child: Container(
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: Color(0x350B5D6B),
                    blurRadius: 16,
                    offset: Offset(0, 5),
                  ),
                ],
              ),
              child: ClipOval(
                child: SizedBox.square(
                  dimension: 112,
                  child: image == null
                      ? ColoredBox(
                          key: const Key('profile_avatar_placeholder'),
                          color: colors.primaryContainer,
                          child: Icon(
                            Icons.person_outline,
                            size: 48,
                            color: colors.onPrimaryContainer,
                          ),
                        )
                      : RawImage(
                          key: Key(
                            hasDraft
                                ? 'profile_photo_preview'
                                : 'profile_saved_photo',
                          ),
                          image: image,
                          fit: BoxFit.cover,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
      const SizedBox(height: 16),
      Text(
        caption,
        key: const Key('profile_photo_caption'),
        style: theme.textTheme.titleMedium,
      ),
      const SizedBox(height: 6),
      Text(
        'JPG, PNG or WebP · Up to 5 MB. '
        'Choosing a photo does not upload it.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: colors.onSurfaceVariant,
        ),
      ),
      if (_busyLabel != null || _avatarLoading) ...[
        const SizedBox(height: 16),
        Semantics(
          liveRegion: true,
          child: Text(
            _busyLabel ?? 'Loading saved photo…',
            key: const Key('profile_photo_loading'),
          ),
        ),
        const SizedBox(height: 8),
        const LinearProgressIndicator(),
      ],
      if (_avatarError != null) ...[
        const SizedBox(height: 16),
        Text(
          _avatarError!,
          key: const Key('profile_avatar_error'),
          style: TextStyle(color: colors.error),
        ),
      ],
      if (feedbackError != null) ...[
        const SizedBox(height: 16),
        Semantics(
          liveRegion: true,
          child: Text(
            feedbackError,
            key: const Key('profile_photo_error'),
            style: TextStyle(color: colors.error),
          ),
        ),
      ],
      if (_notice != null) ...[
        const SizedBox(height: 16),
        Semantics(
          liveRegion: true,
          child: Text(_notice!, key: const Key('profile_photo_notice')),
        ),
      ],
      if (draftChanged) ...[
        const SizedBox(height: 12),
        const Text(
          'Your account changed while this preview was open. '
          'Cancel the preview and choose again.',
        ),
      ],
      if (_mustReload) ...[
        const SizedBox(height: 12),
        const Text(
          'The latest saved profile could not be verified. Use Check saved '
          'profile before making another photo change. This discards any '
          'unsaved preview; it never repeats an upload or removal.',
        ),
      ],
      const SizedBox(height: 20),
      if (_removalRevision != null) ...[
        const Text(
          'Remove your saved profile photo?',
          key: Key('profile_remove_confirmation'),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            _button(
              'Remove photo',
              'profile_confirm_remove_button',
              _idle ? () => unawaited(_removePhoto()) : null,
              primary: true,
            ),
            _button(
              'Keep photo',
              'profile_keep_photo_button',
              _idle
                  ? () => setState(() {
                      _removalRevision = null;
                    })
                  : null,
            ),
          ],
        ),
      ] else
        LayoutBuilder(
          builder: (context, constraints) {
            final buttons = <Widget>[
              Tooltip(
                message: hasSavedPhoto
                    ? 'Replace profile photo'
                    : 'Choose profile photo',
                child: _button(
                  hasSavedPhoto ? 'Replace' : 'Choose',
                  'profile_choose_photo_button',
                  canChange && !hasDraft && !_recoveryRequired
                      ? () => unawaited(_choosePhoto())
                      : null,
                ),
              ),
              if (hasDraft)
                _button(
                  'Save photo',
                  'profile_save_photo_button',
                  canChange && !draftChanged
                      ? () => unawaited(_savePhoto())
                      : null,
                  primary: true,
                ),
              if (hasDraft || _action?.selecting == true)
                _button(
                  'Cancel',
                  'profile_cancel_photo_button',
                  (_action == null || _action!.selecting) &&
                          !session.isUpdatingProfileImage &&
                          !session.isReloadingProfile
                      ? _cancelPreview
                      : null,
                ),
              if (hasSavedPhoto && !hasDraft)
                Tooltip(
                  message: 'Remove profile photo',
                  child: _button(
                    'Remove',
                    'profile_remove_photo_button',
                    canChange ? _askToRemove : null,
                  ),
                ),
              if (_recoveryRequired)
                _button(
                  'Retry photo recovery',
                  'profile_retry_recovery_button',
                  _idle ? () => unawaited(_retryRecovery()) : null,
                ),
              if (_avatarError != null && !hasDraft)
                _button(
                  'Retry photo display',
                  'profile_retry_avatar_button',
                  _idle ? _retryAvatar : null,
                ),
              // The normal Refresh button is replaced with a read-only
              // automatic check on entry/resume. Keep explicit reconciliation
              // available only when a previous result could not be confirmed.
              if (_mustReload)
                Tooltip(
                  message: 'Verify the latest saved profile on the server',
                  child: _button(
                    'Check saved profile',
                    'profile_check_server_state_button',
                    _idle && session.canReloadProfile
                        ? () => unawaited(_reloadProfile())
                        : null,
                  ),
                ),
            ];

            final scaledTextSize = MediaQuery.textScalerOf(context).scale(16);
            final useRow = constraints.maxWidth >= 260 && scaledTextSize <= 20;
            final columns = useRow
                ? (buttons.length < 3 ? buttons.length : 3)
                : 1;
            final buttonWidth =
                (constraints.maxWidth - 8 * (columns - 1)) / columns;

            return Wrap(
              spacing: 8,
              runSpacing: 12,
              children: [
                for (final button in buttons)
                  SizedBox(width: buttonWidth, child: button),
              ],
            );
          },
        ),
    ]);
  }

  Future<void> _openAccountEditing() async {
    if (!_idle ||
        _mustReload ||
        _draft != null ||
        _removalRevision != null ||
        _recoveryRequired) {
      return;
    }

    final outcome = await Navigator.of(context).push<AccountEditingOutcome>(
      MaterialPageRoute<AccountEditingOutcome>(
        builder: (_) => AccountEditingScreen(scope: widget.scope),
      ),
    );
    if (!_current) return;

    // The editor returns success only after the controller has accepted
    // updated account data. Show feedback on the destination Profile route.
    if (outcome == AccountEditingOutcome.detailsSaved) {
      _showTemporaryMessage('Account details updated successfully.');
    }
    _scheduleAutomaticProfileRead();
  }

  Widget _detail(BuildContext context, String label, String value, String id) {
    final theme = Theme.of(context);
    final trimmed = value.trim();

    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            trimmed.isEmpty ? 'Not provided' : trimmed,
            key: Key(id),
            softWrap: true,
            style: theme.textTheme.bodyLarge?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    final theme = Theme.of(context);

    if (!_current || !identical(session, _session)) {
      return const Text(
        'Your profile is not available for this session.',
        key: Key('shared_profile_unavailable'),
      );
    }

    final user = session.currentUser!;

    return ConstrainedBox(
      key: const Key('shared_profile_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'Profile',
              key: const Key('shared_profile_heading'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 16),
          _photoCard(context),
          const SizedBox(height: 18),
          _card(context, [
            Semantics(
              header: true,
              child: Text(
                'Account Details',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            _detail(context, 'Username', user.username, 'profile_username'),
            _detail(context, 'Email address', user.email, 'profile_email'),
            _detail(
              context,
              'Phone number',
              user.phoneNumber,
              'profile_phone_number',
            ),
            _detail(
              context,
              'Account type',
              user.role == 'driver' ? 'Driver' : 'Provider',
              'profile_role',
            ),
            _detail(
              context,
              'Email verification',
              'Verified',
              'profile_email_verification',
            ),
          ]),
          const SizedBox(height: 20),
          _button(
            'Edit account',
            'profile_edit_account_button',
            _idle &&
                    !_mustReload &&
                    _draft == null &&
                    _removalRevision == null &&
                    !_recoveryRequired
                ? () => unawaited(_openAccountEditing())
                : null,
            primary: true,
          ),
          // The authenticated shell places Logout in the Profile app bar.
          // Do not render a second, button-like Logout below account details.
        ],
      ),
    );
  }

  @override
  void dispose() {
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
    _session?.removeListener(_onSessionChanged);

    _invalidateLocalWork();
    _loader?.dispose();
    _avatarDecoder.dispose();
    _previewDecoder.dispose();

    // The application provider, not this screen, owns _picker.
    super.dispose();
  }
}
