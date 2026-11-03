import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;

  bool failTokenReads = false;
  bool failSuppressionWrites = false;
  bool leaveRefreshOnClear = false;
  bool pauseNextUnblock = false;

  final unblockStarted = Completer<void>();
  final finishUnblock = Completer<void>();
  final markerWrites = <bool>[];

  @override
  Future<String?> readAccessToken() async {
    if (failTokenReads) {
      throw StateError('Simulated access-token read failure.');
    }
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    if (failTokenReads) {
      throw StateError('Simulated refresh-token read failure.');
    }
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async => marker;

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    if (suppressed && failSuppressionWrites) {
      throw StateError('Simulated marker-write failure.');
    }

    if (!suppressed && pauseNextUnblock) {
      pauseNextUnblock = false;
      unblockStarted.complete();
      await finishUnblock.future;
    }

    marker = suppressed;
    markerWrites.add(suppressed);
  }

  @override
  Future<void> saveAccessToken(String token) async {
    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    access = null;

    if (!leaveRefreshOnClear) {
      refresh = null;
    }
  }
}

// All credential values below are deliberately fictional, non-JWT labels.

const _boundA = SessionTokenPair(
  accessToken: 'fixture-a-access-1',
  refreshToken: 'fixture-a-refresh-1',
  validatedUserId: 1,
);

const _boundA2 = SessionTokenPair(
  accessToken: 'fixture-a-access-2',
  refreshToken: 'fixture-a-refresh-2',
  validatedUserId: 1,
);

const _boundA3 = SessionTokenPair(
  accessToken: 'fixture-a-access-3',
  refreshToken: 'fixture-a-refresh-3',
  validatedUserId: 1,
);

const _boundB = SessionTokenPair(
  accessToken: 'fixture-b-access',
  refreshToken: 'fixture-b-refresh',
  validatedUserId: 2,
);

const _legacyA = SessionTokenPair(
  accessToken: 'fixture-legacy-access-1',
  refreshToken: 'fixture-legacy-refresh-1',
);

const _legacyA2 = SessionTokenPair(
  accessToken: 'fixture-legacy-access-2',
  refreshToken: 'fixture-legacy-refresh-2',
);

class _Barrier {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future;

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

class _ObservedStorage extends _MemoryStorage {
  final events = <String>[];

  Future<void> Function(String)? beforeAccessWrite;
  Future<void> Function(String)? beforeRefreshWrite;
  Future<void> Function(bool)? beforeMarkerWrite;
  Future<void> Function()? beforeClear;

  bool failAccessDeletion = false;
  bool failRefreshDeletion = false;
  bool failReadsAfterClear = false;

  int clearCalls = 0;

  @override
  Future<String?> readAccessToken() async {
    events.add('read:access');

    if (failReadsAfterClear && clearCalls > 0) {
      throw StateError('Simulated cleanup verification failure.');
    }

    return super.readAccessToken();
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read:refresh');

    if (failReadsAfterClear && clearCalls > 0) {
      throw StateError('Simulated cleanup verification failure.');
    }

    return super.readRefreshToken();
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    events.add('read:marker');
    return super.readRestorationSuppressed();
  }

  @override
  Future<void> saveAccessToken(String token) async {
    events.add('access:start:$token');

    final hook = beforeAccessWrite;
    if (hook != null) {
      await hook(token);
    }

    await super.saveAccessToken(token);
    events.add('access:done:$token');
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    events.add('refresh:start:$token');

    final hook = beforeRefreshWrite;
    if (hook != null) {
      await hook(token);
    }

    await super.saveRefreshToken(token);
    events.add('refresh:done:$token');
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    events.add('marker:start:$suppressed');

    final hook = beforeMarkerWrite;
    if (hook != null) {
      await hook(suppressed);
    }

    await super.writeRestorationSuppressed(suppressed);
    events.add('marker:done:$suppressed');
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    events.add('clear:start');

    final hook = beforeClear;
    if (hook != null) {
      await hook();
    }

    // This models independent deletion attempts in the fake.
    // It does not test the real secure-storage plugin implementation.
    Object? firstError;

    events.add('delete:access');

    if (failAccessDeletion) {
      firstError = StateError('Simulated access deletion failure.');
    } else {
      access = null;
    }

    events.add('delete:refresh');

    if (failRefreshDeletion) {
      firstError ??= StateError('Simulated refresh deletion failure.');
    } else if (!leaveRefreshOnClear) {
      refresh = null;
    }

    events.add('clear:end');

    if (firstError != null) {
      throw firstError;
    }
  }
}

class _CoordinatorCase {
  _CoordinatorCase() {
    tokens = SessionTokenCoordinator(storage);
    tokens.beginLifecycle();

    addTearDown(() async {
      // Release every barrier before waiting for outstanding operations.
      for (final barrier in _barriers) {
        barrier.release();
      }

      try {
        await Future.wait<void>(_outcomes);
      } finally {
        tokens.dispose();
      }
    });
  }

  final storage = _ObservedStorage();

  late final SessionTokenCoordinator tokens;

  final _barriers = <_Barrier>[];
  final _outcomes = <Future<void>>[];

  int get version => tokens.version;

  _Barrier barrier() {
    final result = _Barrier();
    _barriers.add(result);
    return result;
  }

  Future<void> succeeds(FutureOr<void> Function() action) {
    final result = expectLater(Future<void>.sync(action), completes);

    _outcomes.add(result);
    return result;
  }

  Future<void> fails(FutureOr<void> Function() action, Matcher errorMatcher) {
    final result = expectLater(
      Future<void>.sync(action),
      throwsA(errorMatcher),
    );

    _outcomes.add(result);
    return result;
  }

  Future<void> commit(SessionTokenPair pair) {
    return succeeds(() => tokens.commitValidatedSession(version, pair));
  }
}

// If an operation finishes before reaching its expected barrier,
// report that immediately instead of waiting indefinitely.
//
// Future.any installs handlers on both futures. The losing branch
// remains handled when the operation later completes.
Future<void> _reachBeforeCompletion(_Barrier barrier, Future<void> operation) {
  return Future.any<void>([
    barrier.reached,
    operation.then<void>((_) {
      throw StateError(
        'The watched operation completed before reaching its barrier.',
      );
    }),
  ]).timeout(
    const Duration(seconds: 15),
    onTimeout: () => throw StateError(
      'The watched operation did not reach its expected test barrier.',
    ),
  );
}

void _expectHidden(_CoordinatorCase h) {
  expect(h.tokens.activeTokens, isNull);
  expect(h.tokens.activeCredentialSnapshot, isNull);
}

void _expectNoCapture(_CoordinatorCase h) {
  expect(
    h.tokens.captureCredentialsForLogout(version: h.version, expectedUserId: 1),
    isNull,
  );
}

void _expectCapture(_CoordinatorCase h, SessionTokenPair pair, int revision) {
  final capture = h.tokens.captureCredentialsForLogout(
    version: h.version,
    expectedUserId: pair.validatedUserId!,
  );

  expect(capture, isNotNull);

  final value = capture!;

  expect(value.accessToken, pair.accessToken);
  expect(value.refreshToken, pair.refreshToken);
  expect(value.userId, pair.validatedUserId);
  expect(value.lifecycleVersion, h.version);
  expect(value.revision, revision);
  expect(value.toString(), 'LogoutCredentialSnapshot(<redacted>)');
}

// Installs a one-shot pause for a selected write.
//
// With failAfterPause=true, the fake mutates the selected slot before
// throwing. This models an uncertain/partially completed native write.
void _pauseNextWrite(
  _ObservedStorage storage,
  String stage,
  _Barrier barrier, {
  bool failAfterPause = false,
}) {
  switch (stage) {
    case 'access':
      storage.beforeAccessWrite = (token) async {
        storage.beforeAccessWrite = null;
        await barrier.pause();

        if (failAfterPause) {
          storage.access = token;
          throw StateError('Simulated partial access write failure.');
        }
      };
      break;

    case 'refresh':
      storage.beforeRefreshWrite = (token) async {
        storage.beforeRefreshWrite = null;
        await barrier.pause();

        if (failAfterPause) {
          storage.refresh = token;
          throw StateError('Simulated partial refresh write failure.');
        }
      };
      break;

    case 'marker':
      storage.beforeMarkerWrite = (suppressed) async {
        if (suppressed) {
          return;
        }

        storage.beforeMarkerWrite = null;
        await barrier.pause();

        if (failAfterPause) {
          storage.marker = false;
          throw StateError('Simulated partial marker-clear failure.');
        }
      };
      break;

    default:
      throw ArgumentError.value(stage, 'stage');
  }
}

void _addCoordinatorSecurityTests() {
  group('coordinator logout capture', () {
    test('captures the accepted pair and exact acceptance metadata', () async {
      final h = _CoordinatorCase();

      await h.commit(_boundA);

      final beforeCapture = List<String>.of(h.storage.events);

      _expectCapture(h, _boundA, 1);

      expect(h.tokens.activeTokens, same(_boundA));
      expect(h.tokens.activeCredentialSnapshot!.revision, 1);
      expect(h.storage.events, beforeCapture);
    });

    test('stored but unaccepted credentials cannot be captured', () async {
      final h = _CoordinatorCase();

      h.storage.access = _boundA.accessToken;
      h.storage.refresh = _boundA.refreshToken;

      final saved = await h.tokens.readSavedSession(h.version);

      expect(saved.accessToken, _boundA.accessToken);
      expect(saved.refreshToken, _boundA.refreshToken);

      _expectHidden(h);
      _expectNoCapture(h);
    });

    test(
      'legacy acceptance and refresh remain unbound and uncapturable',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_legacyA);
        _expectNoCapture(h);

        await h.commit(_legacyA2);

        expect(h.tokens.activeTokens, same(_legacyA2));
        expect(h.tokens.activeTokens!.validatedUserId, isNull);
        expect(h.tokens.activeCredentialSnapshot!.revision, 2);

        _expectNoCapture(h);
      },
    );

    test('capture rejects incorrect users and obsolete lifecycles', () async {
      final h = _CoordinatorCase();

      await h.commit(_boundA);

      expect(
        () => h.tokens.captureCredentialsForLogout(
          version: h.version,
          expectedUserId: 2,
        ),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      expect(
        () => h.tokens.captureCredentialsForLogout(
          version: h.version,
          expectedUserId: 0,
        ),
        throwsArgumentError,
      );

      _expectCapture(h, _boundA, 1);

      final oldVersion = h.version;
      h.tokens.beginLifecycle();

      expect(
        () => h.tokens.captureCredentialsForLogout(
          version: oldVersion,
          expectedUserId: 1,
        ),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      _expectHidden(h);
      _expectNoCapture(h);
    });

    test('validated saved-session acceptance enables bound capture', () async {
      final h = _CoordinatorCase();

      h.storage.access = _boundA.accessToken;
      h.storage.refresh = _boundA.refreshToken;

      await h.tokens.readSavedSession(h.version);

      final beforeAcceptance = List<String>.of(h.storage.events);

      await h.succeeds(() => h.tokens.acceptSavedSession(h.version, _boundA));

      _expectCapture(h, _boundA, 1);

      // Acceptance of already-saved credentials performs no token writes.
      expect(h.storage.events, beforeAcceptance);
    });

    test('beginLifecycle clears capture before notifying listeners', () async {
      final h = _CoordinatorCase();

      await h.commit(_boundA);

      var listenerSawClearedCredentials = false;

      h.tokens.addListener(() {
        listenerSawClearedCredentials =
            h.tokens.activeTokens == null &&
            h.tokens.activeCredentialSnapshot == null &&
            h.tokens.captureCredentialsForLogout(
                  version: h.version,
                  expectedUserId: 1,
                ) ==
                null;
      });

      h.tokens.beginLifecycle();

      expect(listenerSawClearedCredentials, isTrue);
    });
  });

  group('coordinator initialization and lifecycle switching', () {
    for (final pair in [_legacyA, _boundA]) {
      final label = pair.validatedUserId == null ? 'legacy' : 'identity-bound';

      test(
        'initial suppression permits the first $label Login commit',
        () async {
          final h = _CoordinatorCase();

          await h.succeeds(() => h.tokens.suppressRestoration(h.version));

          _expectHidden(h);
          _expectNoCapture(h);

          await h.commit(pair);

          expect(h.tokens.activeTokens, same(pair));
          expect(h.storage.marker, isFalse);

          if (pair.validatedUserId == null) {
            _expectNoCapture(h);
          } else {
            _expectCapture(h, pair, 1);
          }
        },
      );
    }

    test(
      'a new lifecycle permits account switching after suppression',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);
        final oldVersion = h.version;

        await h.succeeds(() => h.tokens.suppressRestoration(oldVersion));

        final newVersion = h.tokens.beginLifecycle();

        await h.succeeds(() => h.tokens.suppressRestoration(newVersion));

        await h.commit(_boundB);

        _expectCapture(h, _boundB, 2);

        final beforeStaleCalls = List<String>.of(h.storage.events);

        await h.fails(
          () => h.tokens.commitValidatedSession(oldVersion, _boundA2),
          isA<ObsoleteSessionOperation>(),
        );

        await h.fails(() async {
          await h.tokens.clearCredentials(oldVersion);
        }, isA<ObsoleteSessionOperation>());

        expect(h.storage.events, beforeStaleCalls);
        _expectCapture(h, _boundB, 2);
      },
    );
  });

  group('coordinator candidate isolation', () {
    test('a first candidate is not capturable before acceptance', () async {
      final h = _CoordinatorCase();
      final pause = h.barrier();

      _pauseNextWrite(h.storage, 'access', pause);

      final operation = h.commit(_boundA);

      await _reachBeforeCompletion(pause, operation);

      _expectHidden(h);
      _expectNoCapture(h);
      expect(h.storage.access, isNull);

      pause.release();
      await operation;

      _expectCapture(h, _boundA, 1);
    });

    for (final stage in ['access', 'refresh', 'marker']) {
      test('$stage pause exposes only the previous accepted pair', () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        final previousCapture = h.tokens.captureCredentialsForLogout(
          version: h.version,
          expectedUserId: 1,
        )!;

        final pause = h.barrier();
        _pauseNextWrite(h.storage, stage, pause);

        final operation = h.commit(_boundA2);

        await _reachBeforeCompletion(pause, operation);

        _expectHidden(h);
        _expectCapture(h, _boundA, 1);
        expect(h.storage.marker, isTrue);

        if (stage == 'refresh' || stage == 'marker') {
          expect(h.storage.access, _boundA2.accessToken);
        }

        if (stage == 'marker') {
          // Both candidate values are already persisted, but neither
          // has been published as accepted credentials.
          expect(h.storage.refresh, _boundA2.refreshToken);
        }

        pause.release();
        await operation;

        expect(h.tokens.activeTokens, same(_boundA2));
        expect(h.tokens.activeCredentialSnapshot!.revision, 2);
        _expectCapture(h, _boundA2, 2);

        // Previously returned captures remain immutable old-session data.
        expect(previousCapture.accessToken, _boundA.accessToken);
        expect(previousCapture.refreshToken, _boundA.refreshToken);
        expect(previousCapture.revision, 1);
      });
    }

    test('overlapping replacements publish only the current permit', () async {
      final h = _CoordinatorCase();

      await h.commit(_boundA);

      final pause = h.barrier();
      _pauseNextWrite(h.storage, 'access', pause);

      final obsoleteOperation = h.fails(
        () => h.tokens.commitValidatedSession(h.version, _boundA2),
        isA<ObsoleteSessionOperation>(),
      );

      await _reachBeforeCompletion(pause, obsoleteOperation);

      final winningOperation = h.commit(_boundA3);

      _expectHidden(h);
      _expectCapture(h, _boundA, 1);

      pause.release();

      await obsoleteOperation;
      await winningOperation;

      _expectCapture(h, _boundA3, 2);

      expect(h.storage.access, _boundA3.accessToken);
      expect(h.storage.refresh, _boundA3.refreshToken);
      expect(
        h.storage.events,
        isNot(contains('refresh:start:${_boundA2.refreshToken}')),
      );
    });
  });

  group('coordinator security revocation', () {
    for (final action in ['suppress', 'clear']) {
      test(
        '$action blocks capture and subsequent same-lifecycle acceptance',
        () async {
          final h = _CoordinatorCase();

          await h.commit(_boundA);

          if (action == 'suppress') {
            await h.succeeds(() => h.tokens.suppressRestoration(h.version));
          } else {
            await h.succeeds(() async {
              expect(await h.tokens.clearCredentials(h.version), isTrue);
            });
          }

          _expectHidden(h);
          _expectNoCapture(h);
          expect(h.storage.marker, isTrue);

          final beforeRejectedCalls = List<String>.of(h.storage.events);

          await h.fails(
            () => h.tokens.commitValidatedSession(h.version, _boundA2),
            isA<ObsoleteSessionOperation>(),
          );

          await h.fails(
            () => h.tokens.acceptSavedSession(h.version, _boundA2),
            isA<ObsoleteSessionOperation>(),
          );

          expect(h.storage.events, beforeRejectedCalls);
          _expectNoCapture(h);
        },
      );
    }

    test(
      'cleanup before first acceptance still revokes the lifecycle',
      () async {
        final h = _CoordinatorCase();

        expect(await h.tokens.clearCredentials(h.version), isTrue);

        await h.fails(
          () => h.tokens.commitValidatedSession(h.version, _boundA),
          isA<ObsoleteSessionOperation>(),
        );

        _expectNoCapture(h);

        h.tokens.beginLifecycle();

        await h.succeeds(() => h.tokens.suppressRestoration(h.version));

        await h.commit(_boundB);
        _expectCapture(h, _boundB, 1);
      },
    );

    for (final action in ['suppress', 'clear']) {
      test('$action during final marker write prevents publication', () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        final pause = h.barrier();
        _pauseNextWrite(h.storage, 'marker', pause);

        final oldOperation = h.fails(
          () => h.tokens.commitValidatedSession(h.version, _boundA2),
          isA<ObsoleteSessionOperation>(),
        );

        await _reachBeforeCompletion(pause, oldOperation);

        final Future<void> securityOperation;

        if (action == 'suppress') {
          securityOperation = h.succeeds(
            () => h.tokens.suppressRestoration(h.version),
          );
        } else {
          securityOperation = h.succeeds(() async {
            expect(await h.tokens.clearCredentials(h.version), isTrue);
          });
        }

        // Revocation happens synchronously, before queued storage work.
        _expectHidden(h);
        _expectNoCapture(h);

        await h.fails(
          () => h.tokens.commitValidatedSession(h.version, _boundA3),
          isA<ObsoleteSessionOperation>(),
        );

        pause.release();

        await oldOperation;
        await securityOperation;

        expect(h.storage.marker, isTrue);
        _expectNoCapture(h);

        if (action == 'clear') {
          expect(h.storage.access, isNull);
          expect(h.storage.refresh, isNull);
        } else {
          final saved = await h.tokens.readSavedSession(h.version);
          expect(saved.restorationSuppressed, isTrue);
        }
      });
    }
  });

  group('coordinator strict identity metadata', () {
    final transitions = <String, List<SessionTokenPair>>{
      'known to different user': [_boundA, _boundB],
      'known to missing identity': [_boundA, _legacyA2],
      'legacy to known identity': [_legacyA, _boundA2],
    };

    for (final entry in transitions.entries) {
      for (final useSavedAcceptance in [false, true]) {
        final method = useSavedAcceptance ? 'saved acceptance' : 'commit';

        test('${entry.key} is rejected through $method', () async {
          final h = _CoordinatorCase();
          final accepted = entry.value[0];
          final candidate = entry.value[1];

          await h.commit(accepted);

          final before = List<String>.of(h.storage.events);
          final revision = h.tokens.activeCredentialSnapshot!.revision;

          await h.fails(() {
            if (useSavedAcceptance) {
              return h.tokens.acceptSavedSession(h.version, candidate);
            }

            return h.tokens.commitValidatedSession(h.version, candidate);
          }, isA<ObsoleteSessionOperation>());

          expect(h.storage.events, before);
          expect(h.tokens.activeTokens, same(accepted));
          expect(
            h.tokens.activeTokens!.validatedUserId,
            accepted.validatedUserId,
          );
          expect(h.tokens.activeCredentialSnapshot!.revision, revision);
          expect(h.storage.access, accepted.accessToken);
          expect(h.storage.refresh, accepted.refreshToken);
          expect(h.storage.marker, isFalse);
        });
      }
    }
  });

  group('coordinator storage failures and persistent repair', () {
    for (final stage in ['access', 'refresh', 'marker']) {
      test(
        'current $stage failure revokes capture and repairs suppression',
        () async {
          final h = _CoordinatorCase();

          await h.commit(_boundA);

          final pause = h.barrier();
          pause.release();

          _pauseNextWrite(h.storage, stage, pause, failAfterPause: true);

          await h.fails(
            () => h.tokens.commitValidatedSession(h.version, _boundA2),
            isA<SessionStorageException>(),
          );

          _expectHidden(h);
          _expectNoCapture(h);

          expect(h.storage.marker, isTrue);
          expect(h.storage.clearCalls, 0);

          await h.fails(
            () => h.tokens.commitValidatedSession(h.version, _boundA3),
            isA<ObsoleteSessionOperation>(),
          );

          // A repaired persistent marker also protects a new coordinator,
          // modelling a restart after successful repair.
          final restarted = SessionTokenCoordinator(h.storage);
          addTearDown(restarted.dispose);

          final restartedVersion = restarted.beginLifecycle();
          final restartedSaved = await restarted.readSavedSession(
            restartedVersion,
          );

          expect(restartedSaved.restorationSuppressed, isTrue);
          expect(restarted.activeTokens, isNull);

          // An intentional fresh Login uses a new lifecycle.
          h.tokens.beginLifecycle();

          await h.succeeds(() => h.tokens.suppressRestoration(h.version));

          await h.commit(_boundB);
          _expectCapture(h, _boundB, 2);
        },
      );

      test(
        'obsolete $stage failure repairs before newer-session writes',
        () async {
          final h = _CoordinatorCase();

          await h.commit(_boundA);
          final oldVersion = h.version;

          final failedWrite = h.barrier();
          final repair = h.barrier();

          _pauseNextWrite(h.storage, stage, failedWrite, failAfterPause: true);

          var oldCommitSettled = false;

          final oldOperation = h.fails(() async {
            try {
              await h.tokens.commitValidatedSession(oldVersion, _boundA2);
            } finally {
              oldCommitSettled = true;
            }
          }, isA<ObsoleteSessionOperation>());

          await _reachBeforeCompletion(failedWrite, oldOperation);

          // The selected candidate write is already paused. Therefore
          // the next true marker write is the repair attempt.
          h.storage.beforeMarkerWrite = (suppressed) async {
            if (suppressed) {
              h.storage.beforeMarkerWrite = null;
              await repair.pause();
            }
          };

          final newVersion = h.tokens.beginLifecycle();
          final newerOperation = h.commit(_boundB);

          failedWrite.release();

          await _reachBeforeCompletion(repair, oldOperation);

          expect(h.version, newVersion);
          expect(oldCommitSettled, isFalse);
          _expectHidden(h);
          _expectNoCapture(h);

          expect(
            h.storage.events,
            isNot(contains('access:start:${_boundB.accessToken}')),
          );

          repair.release();

          await oldOperation;
          await newerOperation;

          expect(oldCommitSettled, isTrue);
          _expectCapture(h, _boundB, 2);

          expect(h.storage.access, _boundB.accessToken);
          expect(h.storage.refresh, _boundB.refreshToken);
          expect(h.storage.marker, isFalse);
          expect(h.storage.clearCalls, 0);

          final repairCompleted = h.storage.events.lastIndexOf(
            'marker:done:true',
          );
          final newerWriteStarted = h.storage.events.indexOf(
            'access:start:${_boundB.accessToken}',
          );

          expect(repairCompleted, greaterThanOrEqualTo(0));
          expect(newerWriteStarted, greaterThan(repairCompleted));
        },
      );
    }

    test('failed repair blocks restoration until safe fresh Login', () async {
      final h = _CoordinatorCase();

      await h.commit(_boundA);

      final failedMarkerWrite = h.barrier();

      _pauseNextWrite(
        h.storage,
        'marker',
        failedMarkerWrite,
        failAfterPause: true,
      );

      final failedOperation = h.fails(
        () => h.tokens.commitValidatedSession(h.version, _boundA2),
        isA<SessionStorageException>(),
      );

      await _reachBeforeCompletion(failedMarkerWrite, failedOperation);

      // Candidate tokens are already written. Now make the subsequent
      // persistent suppression repair fail too.
      h.storage.failSuppressionWrites = true;
      failedMarkerWrite.release();

      await failedOperation;

      expect(h.storage.marker, isFalse);
      expect(h.storage.access, _boundA2.accessToken);
      expect(h.storage.refresh, _boundA2.refreshToken);
      expect(h.storage.clearCalls, 0);

      _expectHidden(h);
      _expectNoCapture(h);

      // Keep the same coordinator so its persistent-uncertainty
      // knowledge survives the lifecycle change.
      h.tokens.beginLifecycle();

      await h.fails(() async {
        await h.tokens.readSavedSession(h.version);
      }, isA<SessionStorageException>());

      _expectHidden(h);
      _expectNoCapture(h);

      h.storage.failSuppressionWrites = false;
      h.tokens.beginLifecycle();

      await h.succeeds(() => h.tokens.suppressRestoration(h.version));

      await h.commit(_boundB);

      _expectCapture(h, _boundB, 2);
      expect(h.storage.marker, isFalse);
    });
  });

  group('coordinator cleanup protocol', () {
    test(
      'successful cleanup revokes immediately and verifies both slots',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        final start = h.storage.events.length;

        final cleanup = h.succeeds(() async {
          expect(await h.tokens.clearCredentials(h.version), isTrue);
        });

        _expectHidden(h);
        _expectNoCapture(h);

        await cleanup;

        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);

        expect(
          h.storage.events.skip(start).toList(),
          containsAllInOrder([
            'marker:done:true',
            'clear:start',
            'delete:access',
            'delete:refresh',
            'clear:end',
            'read:access',
            'read:refresh',
          ]),
        );
      },
    );

    for (final slot in ['access', 'refresh']) {
      test(
        '$slot deletion failure is not reported as successful cleanup',
        () async {
          final h = _CoordinatorCase();

          await h.commit(_boundA);

          h.storage.failAccessDeletion = slot == 'access';
          h.storage.failRefreshDeletion = slot == 'refresh';

          final start = h.storage.events.length;

          await h.fails(() async {
            await h.tokens.clearCredentials(h.version);
          }, isA<SessionStorageException>());

          expect(h.storage.clearCalls, 1);
          expect(h.storage.marker, isTrue);

          expect(
            h.storage.events.skip(start).toList(),
            containsAllInOrder([
              'delete:access',
              'delete:refresh',
              'clear:end',
              'read:access',
              'read:refresh',
            ]),
          );

          expect(
            h.storage.access,
            slot == 'access' ? _boundA.accessToken : isNull,
          );
          expect(
            h.storage.refresh,
            slot == 'refresh' ? _boundA.refreshToken : isNull,
          );

          _expectHidden(h);
          _expectNoCapture(h);
        },
      );
    }

    test(
      'suppression failure does not prevent cleanup and verification',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        h.storage.failSuppressionWrites = true;
        final start = h.storage.events.length;

        await h.fails(() async {
          await h.tokens.clearCredentials(h.version);
        }, isA<SessionStorageException>());

        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);

        expect(
          h.storage.events.skip(start).toList(),
          containsAllInOrder([
            'marker:start:true',
            'clear:start',
            'delete:access',
            'delete:refresh',
            'clear:end',
            'read:access',
            'read:refresh',
          ]),
        );

        _expectNoCapture(h);

        // Empty storage permits normal Login despite uncertain suppression.
        h.tokens.beginLifecycle();
        final saved = await h.tokens.readSavedSession(h.version);

        expect(saved.restorationSuppressed, isFalse);
        expect(saved.accessToken, isNull);
        expect(saved.refreshToken, isNull);
      },
    );

    test(
      'unreadable verification is failure and cleanup can be retried',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        h.storage.failReadsAfterClear = true;

        await h.fails(() async {
          await h.tokens.clearCredentials(h.version);
        }, isA<SessionStorageException>());

        // The fake deleted the values, but the coordinator could not verify
        // that fact and must not report successful cleanup.
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.events, contains('read:access'));

        _expectNoCapture(h);

        h.storage.failReadsAfterClear = false;
        final retryStart = h.storage.events.length;

        expect(await h.tokens.clearCredentials(h.version), isTrue);
        expect(h.storage.clearCalls, 2);

        expect(
          h.storage.events.skip(retryStart).toList(),
          containsAllInOrder(['clear:end', 'read:access', 'read:refresh']),
        );

        await h.fails(
          () => h.tokens.commitValidatedSession(h.version, _boundA2),
          isA<ObsoleteSessionOperation>(),
        );
      },
    );

    test(
      'silent leftovers remain suppressed and cleanup-only retry works',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);

        h.storage.leaveRefreshOnClear = true;

        expect(await h.tokens.clearCredentials(h.version), isFalse);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, _boundA.refreshToken);
        expect(h.storage.marker, isTrue);

        _expectNoCapture(h);

        final restarted = SessionTokenCoordinator(h.storage);
        addTearDown(restarted.dispose);

        final saved = await restarted.readSavedSession(
          restarted.beginLifecycle(),
        );

        expect(saved.restorationSuppressed, isTrue);
        expect(restarted.activeTokens, isNull);

        await h.fails(
          () => h.tokens.commitValidatedSession(h.version, _boundA2),
          isA<ObsoleteSessionOperation>(),
        );

        h.storage.leaveRefreshOnClear = false;

        expect(await h.tokens.clearCredentials(h.version), isTrue);
        expect(h.storage.clearCalls, 2);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
      },
    );

    test(
      'old queued cleanup cannot delete newer-session credentials',
      () async {
        final h = _CoordinatorCase();

        await h.commit(_boundA);
        final oldVersion = h.version;

        final pause = h.barrier();

        h.storage.beforeClear = () async {
          h.storage.beforeClear = null;
          await pause.pause();
        };

        final oldCleanup = h.fails(() async {
          await h.tokens.clearCredentials(oldVersion);
        }, isA<ObsoleteSessionOperation>());

        await _reachBeforeCompletion(pause, oldCleanup);

        h.tokens.beginLifecycle();
        final newerCommit = h.commit(_boundB);

        pause.release();

        await oldCleanup;
        await newerCommit;

        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, _boundB.accessToken);
        expect(h.storage.refresh, _boundB.refreshToken);

        _expectCapture(h, _boundB, 2);

        final beforeStaleRetry = List<String>.of(h.storage.events);

        await h.fails(() async {
          await h.tokens.clearCredentials(oldVersion);
        }, isA<ObsoleteSessionOperation>());

        expect(h.storage.events, beforeStaleRetry);
        expect(h.storage.clearCalls, 1);

        _expectCapture(h, _boundB, 2);
      },
    );
  });
}

void main() {
  test('empty credentials allow normal Login despite marker', () async {
    final storage = _MemoryStorage()..marker = true;
    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    final saved = await coordinator.readSavedSession(version);

    expect(saved.restorationSuppressed, isFalse);
    expect(saved.accessToken, isNull);
    expect(saved.refreshToken, isNull);
    expect(storage.marker, isTrue);
  });

  test('suppression blocks saved credentials', () async {
    final storage = _MemoryStorage()
      ..marker = true
      ..access = 'fixture-access'
      ..refresh = 'fixture-refresh';

    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    final saved = await coordinator.readSavedSession(version);

    expect(saved.restorationSuppressed, isTrue);
    expect(saved.accessToken, isNull);
    expect(saved.refreshToken, isNull);
    expect(coordinator.activeTokens, isNull);
  });

  test('storage read failure does not accept credentials', () async {
    final storage = _MemoryStorage()
      ..marker = true
      ..failTokenReads = true;

    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    await expectLater(
      coordinator.readSavedSession(version),
      throwsA(isA<SessionStorageException>()),
    );

    expect(coordinator.activeTokens, isNull);
  });

  test('validated tokens are saved and accepted', () async {
    final storage = _MemoryStorage();
    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    await coordinator.commitValidatedSession(
      version,
      const SessionTokenPair(
        accessToken: 'new-access',
        refreshToken: 'new-refresh',
      ),
    );

    expect(storage.access, 'new-access');
    expect(storage.refresh, 'new-refresh');
    expect(storage.marker, isFalse);
    expect(coordinator.activeTokens?.accessToken, 'new-access');
    expect(coordinator.activeTokens?.refreshToken, 'new-refresh');
  });

  test('successful cleanup stays signed out after restart', () async {
    final storage = _MemoryStorage()
      ..access = 'old-access'
      ..refresh = 'old-refresh';

    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    expect(await coordinator.clearCredentials(version), isTrue);
    expect(storage.marker, isTrue);
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);

    // A new coordinator simulates a new app process.
    final restartedCoordinator = SessionTokenCoordinator(storage);
    final restartedVersion = restartedCoordinator.beginLifecycle();
    final saved = await restartedCoordinator.readSavedSession(restartedVersion);

    expect(saved.restorationSuppressed, isFalse);
    expect(saved.accessToken, isNull);
    expect(saved.refreshToken, isNull);
  });

  test('partial cleanup is not reported as successful', () async {
    final storage = _MemoryStorage()
      ..access = 'old-access'
      ..refresh = 'old-refresh'
      ..leaveRefreshOnClear = true;

    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    expect(await coordinator.clearCredentials(version), isFalse);
    expect(storage.marker, isTrue);
    expect(storage.refresh, 'old-refresh');

    final saved = await coordinator.readSavedSession(version);

    expect(saved.restorationSuppressed, isTrue);
    expect(coordinator.activeTokens, isNull);
  });

  test('suppression write failure is reported safely', () async {
    final storage = _MemoryStorage()..failSuppressionWrites = true;

    final coordinator = SessionTokenCoordinator(storage);
    final version = coordinator.beginLifecycle();

    await expectLater(
      coordinator.suppressRestoration(version),
      throwsA(isA<SessionStorageException>()),
    );

    expect(coordinator.activeTokens, isNull);
  });

  test('obsolete marker clear is repaired before new barrier', () async {
    final storage = _MemoryStorage()..pauseNextUnblock = true;
    final coordinator = SessionTokenCoordinator(storage);
    final oldVersion = coordinator.beginLifecycle();

    final oldOutcome = expectLater(
      coordinator.commitValidatedSession(
        oldVersion,
        const SessionTokenPair(
          accessToken: 'fixture-access-A',
          refreshToken: 'fixture-refresh-A',
        ),
      ),
      throwsA(isA<ObsoleteSessionOperation>()),
    );

    // Pause while the old operation is completing its final marker write.
    await storage.unblockStarted.future;

    // A newer authentication lifecycle begins.
    final newVersion = coordinator.beginLifecycle();
    final barrier = coordinator.suppressRestoration(newVersion);

    // The old operation is allowed to finish its native write.
    storage.finishUnblock.complete();

    await oldOutcome;
    await barrier;

    expect(storage.markerWrites, [true, false, true]);
    expect(storage.marker, isTrue);
    expect(coordinator.activeTokens, isNull);

    // The new lifecycle may safely commit its own credentials.
    await coordinator.commitValidatedSession(
      newVersion,
      const SessionTokenPair(
        accessToken: 'fixture-access-B',
        refreshToken: 'fixture-refresh-B',
      ),
    );

    expect(storage.access, 'fixture-access-B');
    expect(storage.refresh, 'fixture-refresh-B');
    expect(storage.marker, isFalse);
  });

  _addCoordinatorSecurityTests();
}
