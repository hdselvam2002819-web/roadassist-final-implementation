import 'dart:async';

import 'package:flutter/material.dart';

import '../../config/app_theme.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../services/api_exception.dart';
import '../../services/auth_service.dart';
import '../../state/session_controller.dart';

/// Shared verified Driver/Provider profile editor.
///
/// Each mutation is dispatched at most once. The screen never stores a
/// password or confirmation code in app-wide session state, and asynchronous
/// results are ignored after a role/account/session change.
enum AccountEditingOutcome { detailsSaved }

class AccountEditingScreen extends StatefulWidget {
  const AccountEditingScreen({required this.scope, super.key});

  final ProfileAccountScope scope;

  @override
  State<AccountEditingScreen> createState() => _AccountEditingScreenState();
}

class _AccountEditingScreenState extends State<AccountEditingScreen> {
  final _username = TextEditingController();
  final _phone = TextEditingController();
  final _newEmail = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();

  AuthService? _auth;
  SessionController? _session;
  bool _started = false;
  bool _detailsLoaded = false;
  bool _loading = false;
  bool _busy = false;
  bool _reviewBeforeRetry = false;
  bool _codeSent = false;
  bool _emailChanged = false;
  bool _hidePassword = true;
  String? _error;
  String? _newEmailError;
  String? _notice;

  bool get _current =>
      mounted && _session?.isProfileAccountScopeCurrent(widget.scope) == true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _auth = context.read<AuthService>();
    _session = context.read<SessionController>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current) unawaited(_loadDetails());
    });
  }

  String _friendlyError(Object error) {
    if (error is ApiException) {
      return error.userMessage;
    }
    return 'The action could not be confirmed. Check your connection and try again.';
  }

  /// UI feedback is independent of whether the server accepted the change.
  /// A failed SnackBar must never turn a successful email change into an error.
  void _showEmailChangedSnackBar(String message) {
    if (!_current) return;
    try {
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null || !messenger.mounted) {
        setState(() => _notice = message);
        return;
      }
      messenger.removeCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 5),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (_) {
      // The confirmed server result is still authoritative.
      if (_current) setState(() => _notice = message);
    }
  }

  Future<void> _loadDetails() async {
    if (!_current || _busy || _loading || _emailChanged) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // AuthService first uses the existing /me/ guarded read to handle
      // expired access tokens without replaying any profile mutation.
      final details = await _auth!.getEditableAccountDetails();
      if (!_current) return;
      setState(() {
        _username.text = details.username;
        _phone.text = details.phoneNumber;
        _detailsLoaded = true;
        _reviewBeforeRetry = false;
        _notice = null; // The pre-filled fields already show saved details.
      });
    } catch (error) {
      if (_current) {
        setState(() {
          _error = _friendlyError(error);
        });
      }
    } finally {
      if (_current) {
        setState(() => _loading = false);
      }
    }
  }

  /// Renew/validate the accepted account using the existing safely
  /// replayable /me/ GET before dispatching a one-shot mutation.
  Future<bool> _prepareWrite() async {
    if (!_current) return false;
    if (!_session!.canReloadProfile) {
      if (_current) {
        setState(
          () => _error =
              'Another profile action is finishing. '
              'Please retry after it completes.',
        );
      }
      return false;
    }
    final refreshed = await _session!.reloadProfile(scope: widget.scope);
    if (!_current) return false;
    if (!refreshed) {
      setState(
        () => _error =
            'Your account session could not be checked. '
            'The change was not sent. Please try again.',
      );
      return false;
    }
    return true;
  }

  Future<void> _saveDetails() async {
    if (!_current ||
        _busy ||
        _loading ||
        !_detailsLoaded ||
        _reviewBeforeRetry ||
        _emailChanged) {
      return;
    }
    if (_username.text.trim().isEmpty) {
      setState(() => _error = 'Please enter your username.');
      return;
    }
    if (_phone.text.trim().isEmpty) {
      setState(() => _error = 'Please enter your phone number.');
      return;
    }
    if (_username.text.trim().length > 150 || _phone.text.trim().length > 20) {
      setState(() => _error = 'Check the username and phone number lengths.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      if (!await _prepareWrite() || !_current) return;
      await _auth!.updateEditableAccountDetails(
        username: _username.text,
        phoneNumber: _phone.text,
      );
      if (!_current) return;
      final refreshed = await _session!.reloadProfile(scope: widget.scope);
      if (!_current) return;
      if (refreshed) {
        if (!mounted) return;

        // The account data is already accepted by SessionController.
        // Signal the parent Profile route to display feedback after pop.
        Navigator.of(context).pop(AccountEditingOutcome.detailsSaved);
        return;
      }
      setState(() {
        _reviewBeforeRetry = true;
        _notice =
            'Details were saved, but the Profile screen could not refresh. '
            'Tap Check saved details before making another change.';
      });
    } catch (error) {
      if (_current) {
        setState(() {
          // 400/403/409/429 are definitive HTTP rejections. Other results
          // can be ambiguous, so reconcile them before another write.
          final rejected =
              error is ApiException &&
              const {400, 403, 409, 429}.contains(error.statusCode);
          _reviewBeforeRetry = !rejected;
          _error = rejected
              ? _friendlyError(error)
              : '${_friendlyError(error)} Check saved details before retrying.';
        });
      }
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _requestCode() async {
    if (!_current || _busy || _loading || _emailChanged) return;
    final email = _newEmail.text.trim().toLowerCase();
    if (email.isEmpty || !email.contains('@') || !email.contains('.')) {
      setState(() {
        _newEmailError = 'Enter a valid new email address.';
        _error = null;
      });
      return;
    }
    if (email == _session!.currentUser!.email.toLowerCase()) {
      setState(() {
        _newEmailError = 'Enter a different email address.';
        _error = null;
      });
      return;
    }
    if (_password.text.isEmpty) {
      setState(() => _error = 'Enter your current password.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _newEmailError = null;
      _notice = null;
    });
    try {
      if (!await _prepareWrite() || !_current) return;
      final message = await _auth!.requestVerifiedEmailChange(
        newEmail: email,
        currentPassword: _password.text,
      );
      if (!_current) return;
      setState(() {
        _codeSent = true;
        _newEmail.text = email;
        _newEmailError = null;
        _notice = message;
      });
    } catch (error) {
      if (_current) {
        setState(() {
          // A duplicate registered address is rejected by Django (HTTP 400).
          // Display the server's new_email validation beside the input.
          _newEmailError = error is ApiException
              ? error.firstErrorFor('new_email')
              : null;
          _error = _newEmailError == null ? _friendlyError(error) : null;
          // Network ambiguity is not permission to send another request.
          // If the email arrived, the user can enter that code.
        });
      }
    } finally {
      if (mounted) _password.clear();
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _confirmCode() async {
    if (!_current || _busy || !_codeSent || _emailChanged) return;
    if (!RegExp(r'^[0-9]{8}$').hasMatch(_code.text.trim())) {
      setState(
        () => _error = 'Enter the eight-digit code from your new email.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      if (!await _prepareWrite() || !_current) return;
      final message = await _auth!.confirmVerifiedEmailChange(code: _code.text);
      if (!_current) return;
      _password.clear();
      _code.clear();
      setState(() {
        _emailChanged = true;
        _notice = null;
      });
      _showEmailChangedSnackBar(message);
    } catch (error) {
      if (_current) {
        setState(() {
          _error = _friendlyError(error);
        });
      }
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _signOutAfterEmailChange() async {
    if (!_current || !_emailChanged || _busy) return;
    setState(() => _busy = true);

    // Dismiss the confirmation SnackBar before leaving this account scope.
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();

    // The editor was pushed on the app Navigator above SessionGate. Capture
    // that Navigator while this route still has a valid BuildContext.
    final navigator = Navigator.of(context);

    try {
      // logout() synchronously revokes the authenticated UI scope, then
      // performs required local credential cleanup. Its remote revocation
      // result may be rejected because email confirmation already revoked
      // the refresh token; local cleanup must still proceed.
      final logoutFuture = _session!.logout();

      // Dismiss the obsolete editor immediately after session invalidation.
      // The root SessionGate owns what appears next: its login screen after
      // verified local cleanup, or its existing secure recovery/cleanup UI
      // when device cleanup cannot be confirmed. Do not force login here.
      if (navigator.mounted &&
          !_session!.isProfileAccountScopeCurrent(widget.scope)) {
        navigator.popUntil((route) => route.isFirst);
      }

      await logoutFuture;
    } catch (_) {
      // If this route has already been dismissed, SessionGate displays the
      // controller's sanitized failure/recovery state. If logout did not
      // begin, keep the editor and show a safe error without navigating.
      if (_current) {
        setState(() {
          _error =
              'Sign-out could not be verified. Use the session cleanup '
              'option before signing in with your new email.';
        });
      }
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    TextInputType? keyboard,
    bool obscure = false,
    int? maxLength,
    List<TextInputFormatter>? formatters,
    ValueChanged<String>? onChanged,
    String? errorText,
    Key? key,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextField(
        key: key,
        controller: controller,
        enabled: !_busy && !_loading && !_emailChanged,
        keyboardType: keyboard,
        obscureText: obscure,
        maxLength: maxLength,
        inputFormatters: formatters,
        onChanged: onChanged,
        autocorrect: false,
        decoration: InputDecoration(
          labelText: label,
          errorText: errorText,
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 14,
          ),
        ),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(18),
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 16),
          ...children,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Listen to the controller to hide all protected content immediately
    // after an account switch or logout.
    context.watch<SessionController>();
    if (!_current) {
      return const Scaffold(
        body: SafeArea(
          child: Center(child: Text('Your account session has changed.')),
        ),
      );
    }
    final colors = Theme.of(context).colorScheme;
    final user = _session!.currentUser!;
    return PopScope(
      canPop: !_emailChanged,
      child: Scaffold(
        backgroundColor: AppTheme.pageColor,
        appBar: AppBar(
          backgroundColor: AppTheme.headerColor,
          shape: AppTheme.headerBorder,
          title: const Text('Edit account'),
        ),
        body: DecoratedBox(
          decoration: AppTheme.pageGlow,
          child: SafeArea(
            child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_loading) const LinearProgressIndicator(),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _error!,
                          key: const Key('account_edit_error'),
                          style: TextStyle(color: colors.error),
                        ),
                      ),
                    ),
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _notice!,
                          key: const Key('account_edit_notice'),
                        ),
                      ),
                    ),
                  if (_emailChanged)
                    _section('Email updated', [
                      const Text(
                        'Your new email has been verified. Sign out now, then '
                        'sign in again using the new email address.',
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        key: const Key('account_email_signout'),
                        onPressed: _busy
                            ? null
                            : () => unawaited(_signOutAfterEmailChange()),
                        child: const Text('Sign out to continue'),
                      ),
                    ])
                  else ...[
                    _section('Personal details', [
                      const SizedBox(height: 4),
                      _field(
                        'Username',
                        _username,
                        maxLength: 150,
                        key: const Key('account_edit_username'),
                      ),
                      _field(
                        'Phone number',
                        _phone,
                        maxLength: 20,
                        keyboard: TextInputType.phone,
                      ),
                      if (_reviewBeforeRetry || !_detailsLoaded)
                        OutlinedButton.icon(
                          key: const Key('account_check_saved_details'),
                          onPressed: _busy || _loading
                              ? null
                              : () => unawaited(_loadDetails()),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Check saved details'),
                        ),
                      FilledButton(
                        key: const Key('account_save_details'),
                        onPressed:
                            _busy ||
                                _loading ||
                                !_detailsLoaded ||
                                _reviewBeforeRetry
                            ? null
                            : () => unawaited(_saveDetails()),
                        child: const Text('Save details'),
                      ),
                    ]),
                    _section('Change verified email', [
                      Text(
                        'Current email',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        user.email,
                        style: Theme.of(context).textTheme.bodyLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Your current email remains active until the new '
                        'address is verified.',
                      ),
                      const SizedBox(height: 16),
                      if (!_codeSent) ...[
                        _field(
                          'New email address',
                          _newEmail,
                          keyboard: TextInputType.emailAddress,
                          errorText: _newEmailError,
                          onChanged: (_) {
                            if (_newEmailError != null) {
                              setState(() => _newEmailError = null);
                            }
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: TextField(
                            key: const Key('account_current_password'),
                            controller: _password,
                            obscureText: _hidePassword,
                            enabled: !_busy && !_loading,
                            autofillHints: const [AutofillHints.password],
                            decoration: InputDecoration(
                              labelText: 'Current password',
                              border: const OutlineInputBorder(),
                              suffixIcon: IconButton(
                                onPressed: () => setState(
                                  () => _hidePassword = !_hidePassword,
                                ),
                                icon: Icon(
                                  _hidePassword
                                      ? Icons.visibility_outlined
                                      : Icons.visibility_off_outlined,
                                ),
                                tooltip: 'Show or hide password',
                              ),
                            ),
                          ),
                        ),
                        FilledButton(
                          key: const Key('account_request_email_code'),
                          onPressed: _busy || _loading
                              ? null
                              : () => unawaited(_requestCode()),
                          child: const Text('Send verification code'),
                        ),
                        TextButton(
                          onPressed: _busy || _loading
                              ? null
                              : () => setState(() {
                                  _codeSent = true;
                                  _error = null;
                                }),
                          child: const Text('I already received a code'),
                        ),
                      ] else ...[
                        const Text(
                          'Enter the verification code for your new email.',
                        ),
                        const SizedBox(height: 12),
                        _field(
                          'Eight-digit verification code',
                          _code,
                          keyboard: TextInputType.number,
                          maxLength: 8,
                          formatters: [FilteringTextInputFormatter.digitsOnly],
                        ),
                        FilledButton(
                          key: const Key('account_confirm_email_code'),
                          onPressed: _busy || _loading
                              ? null
                              : () => unawaited(_confirmCode()),
                          child: const Text('Confirm new email'),
                        ),
                        const SizedBox(height: 8),
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () => setState(() {
                                  _codeSent = false;
                                  _code.clear();
                                  _notice = null;
                                  _newEmailError = null;
                                  _error = null;
                                }),
                          child: const Text('Request a different code'),
                        ),
                      ],
                    ]),
                  ],
                ],
              ),
            ),
          ),
        ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _username.dispose();
    _phone.dispose();
    _newEmail.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }
}
