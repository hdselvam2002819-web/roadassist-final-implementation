import 'package:flutter/foundation.dart';

import 'token_storage_service.dart';

class ObsoleteSessionOperation implements Exception {
  const ObsoleteSessionOperation();

  @override
  String toString() => 'The session operation is no longer current.';
}

class SessionStorageException implements Exception {
  const SessionStorageException();

  String get userMessage =>
      'This device could not safely read or update saved sign-in data. '
      'Please retry.';

  @override
  String toString() => userMessage;
}

class SessionTokenPair {
  const SessionTokenPair({
    required this.accessToken,
    required this.refreshToken,
    this.validatedUserId,
  });

  final String accessToken;
  final String refreshToken;

  // Supplied only after identity validation through Django.
  // Legacy callers may omit this, but their accepted pair cannot
  // be captured for logout.
  final int? validatedUserId;
}

class SessionCredentialSnapshot {
  const SessionCredentialSnapshot({
    required this.lifecycleVersion,
    required this.revision,
    required this.accessToken,
  });

  final int lifecycleVersion;
  final int revision;
  final String accessToken;
}

class LogoutCredentialSnapshot {
  const LogoutCredentialSnapshot._(
    this._tokens, {
    required this.lifecycleVersion,
    required this.revision,
    required this.userId,
  });

  final int lifecycleVersion;
  final int revision;
  final int userId;

  final SessionTokenPair _tokens;

  String get accessToken => _tokens.accessToken;
  String get refreshToken => _tokens.refreshToken;

  @override
  String toString() => 'LogoutCredentialSnapshot(<redacted>)';
}

enum _CredentialAcceptanceState { initializing, accepted, revoked }

class SavedSession {
  const SavedSession({
    required this.restorationSuppressed,
    this.accessToken,
    this.refreshToken,
  });

  final bool restorationSuppressed;
  final String? accessToken;
  final String? refreshToken;
}

class SessionTokenCoordinator extends ChangeNotifier {
  SessionTokenCoordinator(this.storage);

  final TokenStorageService storage;

  Future<void> _storageQueue = Future<void>.value();

  int _version = 0;
  int _credentialRevision = 0;

  // Lifecycle-owned state.
  bool _suppressed = false;
  bool _storageFaulted = false;

  SessionTokenPair? _activeTokens;
  Object? _replacementOperation;

  _CredentialAcceptanceState _acceptanceState =
      _CredentialAcceptanceState.initializing;

  int? _lifecycleUserId;

  // Shared knowledge of persistent storage, not ownership of a
  // particular authenticated lifecycle. Updated under the queue.
  bool _durablySuppressed = false;
  bool _persistentSuppressionUncertain = false;

  int get version => _version;

  SessionTokenPair? get activeTokens {
    return _suppressed ? null : _activeTokens;
  }

  SessionCredentialSnapshot? get activeCredentialSnapshot {
    final tokens = activeTokens;

    if (tokens == null) {
      return null;
    }

    return SessionCredentialSnapshot(
      lifecycleVersion: _version,
      revision: _credentialRevision,
      accessToken: tokens.accessToken,
    );
  }

  bool isCurrent(int version) => version == _version;

  void requireCurrent(int version) {
    if (!isCurrent(version)) {
      throw const ObsoleteSessionOperation();
    }
  }

  void _requireCanAcceptCredentials(int version) {
    requireCurrent(version);

    if (_acceptanceState == _CredentialAcceptanceState.revoked) {
      throw const ObsoleteSessionOperation();
    }
  }

  bool _ownsReplacement(int version, Object operation) {
    return isCurrent(version) &&
        _acceptanceState != _CredentialAcceptanceState.revoked &&
        identical(_replacementOperation, operation);
  }

  void _requireReplacement(int version, Object operation) {
    _requireCanAcceptCredentials(version);

    if (!identical(_replacementOperation, operation)) {
      throw const ObsoleteSessionOperation();
    }
  }

  LogoutCredentialSnapshot? captureCredentialsForLogout({
    required int version,
    required int expectedUserId,
  }) {
    requireCurrent(version);

    if (expectedUserId <= 0) {
      throw ArgumentError.value(
        expectedUserId,
        'expectedUserId',
        'A positive authenticated user ID is required.',
      );
    }

    if (_acceptanceState == _CredentialAcceptanceState.revoked ||
        _storageFaulted) {
      return null;
    }

    // Suppression permits capture only during a specific replacement.
    if (_suppressed && _replacementOperation == null) {
      return null;
    }

    final tokens = _activeTokens;

    if (tokens == null) {
      return null;
    }

    final validatedUserId = tokens.validatedUserId;

    if (validatedUserId == null || validatedUserId != _lifecycleUserId) {
      return null;
    }

    if (validatedUserId != expectedUserId) {
      throw const ObsoleteSessionOperation();
    }

    if (_nonEmpty(tokens.accessToken) == null ||
        _nonEmpty(tokens.refreshToken) == null) {
      return null;
    }

    return LogoutCredentialSnapshot._(
      tokens,
      lifecycleVersion: version,
      revision: _credentialRevision,
      userId: validatedUserId,
    );
  }

  void _requireCompatibleAcceptedIdentity(SessionTokenPair tokens) {
    final candidateUserId = tokens.validatedUserId;

    if (candidateUserId != null && candidateUserId <= 0) {
      throw ArgumentError.value(
        candidateUserId,
        'validatedUserId',
        'A positive validated user ID is required.',
      );
    }

    // Once a pair has been accepted, metadata must remain identical,
    // including null. Never upgrade, downgrade, guess, or inherit it.
    if (_acceptanceState == _CredentialAcceptanceState.accepted &&
        candidateUserId != _lifecycleUserId) {
      throw const ObsoleteSessionOperation();
    }
  }

  void _discardAcceptedCredentials() {
    _activeTokens = null;
    _replacementOperation = null;
  }

  void _revokeCredentialAcceptance() {
    _acceptanceState = _CredentialAcceptanceState.revoked;
    _discardAcceptedCredentials();
  }

  void _publishAcceptedCredentials(SessionTokenPair tokens) {
    _activeTokens = tokens;
    _lifecycleUserId = tokens.validatedUserId;
    _acceptanceState = _CredentialAcceptanceState.accepted;
    _credentialRevision++;
  }

  int beginLifecycle() {
    _version++;
    _discardAcceptedCredentials();

    _acceptanceState = _CredentialAcceptanceState.initializing;
    _lifecycleUserId = null;
    _storageFaulted = false;

    // Do not reset persistent-state knowledge here.
    // Do not discard the existing in-memory suppression barrier.
    notifyListeners();
    return _version;
  }

  Future<T> _locked<T>(Future<T> Function() action) {
    final result = _storageQueue.then<T>((_) => action());

    _storageQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    return result;
  }

  Future<T> _storageOperation<T>(int version, Future<T> Function() action) {
    return _locked<T>(() async {
      requireCurrent(version);

      try {
        return await action();
      } on ObsoleteSessionOperation {
        rethrow;
      } catch (_) {
        // An obsolete read/storage wrapper cannot revoke a newer
        // lifecycle or report its failure as the newer session's fault.
        requireCurrent(version);
        _revokeCredentialAcceptance();
        throw const SessionStorageException();
      }
    });
  }

  String? _nonEmpty(String? value) {
    if (value == null || value.trim().isEmpty) {
      return null;
    }

    return value;
  }

  Future<SavedSession> readSavedSession(int version) {
    return _storageOperation<SavedSession>(version, () async {
      final persistedSuppression = await storage.readRestorationSuppressed();

      requireCurrent(version);

      final accessToken = _nonEmpty(await storage.readAccessToken());
      requireCurrent(version);

      final refreshToken = _nonEmpty(await storage.readRefreshToken());
      requireCurrent(version);

      _durablySuppressed = persistedSuppression;
      _suppressed = _suppressed || persistedSuppression;

      if (accessToken == null && refreshToken == null) {
        _revokeCredentialAcceptance();
        return const SavedSession(restorationSuppressed: false);
      }

      // Do not trust leftover storage after an unconfirmed persistent
      // repair, even if the new lifecycle has no local storage fault.
      if (_storageFaulted || _persistentSuppressionUncertain) {
        throw const SessionStorageException();
      }

      if (_suppressed) {
        _revokeCredentialAcceptance();
        return const SavedSession(restorationSuppressed: true);
      }

      return SavedSession(
        restorationSuppressed: false,
        accessToken: accessToken,
        refreshToken: refreshToken,
      );
    });
  }

  // Persistent-only mutation. Call only while holding the storage queue.
  // It must not change lifecycle-owned flags, credentials, or permits.
  Future<void> _writePersistentSuppressionLocked() async {
    _durablySuppressed = false;
    _persistentSuppressionUncertain = true;

    await storage.writeRestorationSuppressed(true);

    _durablySuppressed = true;
    _persistentSuppressionUncertain = false;
  }

  // Persistent-only repair attempt. It is intentionally allowed for an
  // obsolete operation, before that operation releases the storage queue.
  Future<void> _repairPersistentSuppressionLocked() async {
    try {
      await _writePersistentSuppressionLocked();
    } catch (_) {
      // The uncertainty flag remains true. Do not claim repair succeeded.
      // Later restoration must not trust remaining credentials.
    }
  }

  Future<void> _forceSuppressionLocked(
    int version, {
    Object? replacementOperation,
  }) async {
    requireCurrent(version);

    if (replacementOperation != null) {
      _requireReplacement(version, replacementOperation);
    }

    _suppressed = true;

    if (replacementOperation == null) {
      _activeTokens = null;
    }

    try {
      await _writePersistentSuppressionLocked();
    } catch (_) {
      requireCurrent(version);

      if (replacementOperation != null) {
        _requireReplacement(version, replacementOperation);
      }

      _storageFaulted = true;
      throw const SessionStorageException();
    }

    requireCurrent(version);

    if (replacementOperation != null) {
      _requireReplacement(version, replacementOperation);
    }

    _storageFaulted = false;
  }

  Future<void> _ensureSuppressed(
    int version, {
    Object? replacementOperation,
  }) async {
    requireCurrent(version);

    if (replacementOperation != null) {
      _requireReplacement(version, replacementOperation);
    }

    if (!_durablySuppressed ||
        _persistentSuppressionUncertain ||
        _storageFaulted) {
      await _forceSuppressionLocked(
        version,
        replacementOperation: replacementOperation,
      );
    }

    requireCurrent(version);

    if (replacementOperation != null) {
      _requireReplacement(version, replacementOperation);
    }
  }

  Future<void> suppressRestoration(int version) {
    requireCurrent(version);

    final isInitialPreparation =
        _acceptanceState == _CredentialAcceptanceState.initializing &&
        _replacementOperation == null;

    _suppressed = true;

    if (isInitialPreparation) {
      _discardAcceptedCredentials();
    } else {
      _revokeCredentialAcceptance();
    }

    return _storageOperation<void>(version, () async {
      await _ensureSuppressed(version);
    });
  }

  Future<void> acceptSavedSession(int version, SessionTokenPair tokens) {
    return _storageOperation<void>(version, () async {
      _requireCanAcceptCredentials(version);

      if (_suppressed) {
        throw const ObsoleteSessionOperation();
      }

      _requireCompatibleAcceptedIdentity(tokens);
      _publishAcceptedCredentials(tokens);
    });
  }

  Future<void> commitValidatedSession(int version, SessionTokenPair tokens) {
    _requireCanAcceptCredentials(version);
    _requireCompatibleAcceptedIdentity(tokens);

    if (_storageFaulted || (_suppressed && _replacementOperation == null)) {
      _activeTokens = null;
    }

    final operation = Object();

    _replacementOperation = operation;
    _suppressed = true;

    return _locked<void>(() async {
      var storageWorkStarted = false;

      try {
        _requireReplacement(version, operation);
        _requireCompatibleAcceptedIdentity(tokens);

        // Even suppression itself may perform a native write.
        storageWorkStarted = true;

        await _ensureSuppressed(version, replacementOperation: operation);

        _requireReplacement(version, operation);
        await storage.saveAccessToken(tokens.accessToken);

        _requireReplacement(version, operation);
        await storage.saveRefreshToken(tokens.refreshToken);

        _requireReplacement(version, operation);

        _durablySuppressed = false;
        _persistentSuppressionUncertain = true;

        await storage.writeRestorationSuppressed(false);

        _requireReplacement(version, operation);

        // No await between final ownership validation and acceptance.
        _persistentSuppressionUncertain = false;
        _suppressed = false;
        _publishAcceptedCredentials(tokens);
      } catch (error) {
        final failedAsObsolete =
            error is ObsoleteSessionOperation ||
            !_ownsReplacement(version, operation);

        if (!failedAsObsolete) {
          // Only the current owning replacement may alter its
          // lifecycle's authentication/storage-failure state.
          _suppressed = true;
          _storageFaulted = true;
          _revokeCredentialAcceptance();
        }

        if (storageWorkStarted) {
          // Always attempt persistent repair after potentially
          // mutating storage, even when the operation is obsolete.
          // This does not alter newer lifecycle-owned state.
          await _repairPersistentSuppressionLocked();
        }

        if (failedAsObsolete || !isCurrent(version)) {
          throw const ObsoleteSessionOperation();
        }

        throw const SessionStorageException();
      } finally {
        if (identical(_replacementOperation, operation)) {
          _replacementOperation = null;
        }
      }
    });
  }

  Future<bool> clearCredentials(int version) {
    requireCurrent(version);

    _suppressed = true;
    _revokeCredentialAcceptance();

    return _locked<bool>(() async {
      requireCurrent(version);

      var operationFailed = false;

      try {
        await _ensureSuppressed(version);
      } on ObsoleteSessionOperation {
        rethrow;
      } catch (_) {
        requireCurrent(version);
        operationFailed = true;
        _storageFaulted = true;
      }

      requireCurrent(version);

      try {
        await storage.clearTokens();
      } catch (_) {
        requireCurrent(version);
        operationFailed = true;
        _storageFaulted = true;
      }

      requireCurrent(version);

      String? accessToken;
      String? refreshToken;

      try {
        accessToken = _nonEmpty(await storage.readAccessToken());
        requireCurrent(version);

        refreshToken = _nonEmpty(await storage.readRefreshToken());
        requireCurrent(version);
      } on ObsoleteSessionOperation {
        rethrow;
      } catch (_) {
        requireCurrent(version);
        _storageFaulted = true;
        throw const SessionStorageException();
      }

      if (operationFailed) {
        throw const SessionStorageException();
      }

      return accessToken == null && refreshToken == null;
    });
  }
}
