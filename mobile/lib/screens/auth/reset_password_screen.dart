import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/api_exception.dart';
import '../../services/auth_service.dart';
import '../../services/session_token_coordinator.dart';

class ResetPasswordScreen extends StatefulWidget {
  const ResetPasswordScreen({super.key});

  @override
  State<ResetPasswordScreen> createState() => _ResetPasswordScreenState();
}

class _ResetPasswordScreenState extends State<ResetPasswordScreen> {
  final _formKey = GlobalKey<FormState>();

  final _uidController = TextEditingController();
  final _tokenController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();

  final Map<String, String> _fieldErrors = {};

  bool _isSubmitting = false;
  bool _isCleaningUp = false;
  bool _outcomeUncertain = false;

  bool _obscureToken = true;
  bool _obscurePassword = true;
  bool _obscureConfirm = true;

  String? _errorMessage;
  PasswordResetResult? _result;

  bool get _isBusy => _isSubmitting || _isCleaningUp;

  @override
  void dispose() {
    _uidController.dispose();
    _tokenController.dispose();
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  String? _validateUid(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Please enter the UID from your reset email.';
    }

    return _fieldErrors['uid'];
  }

  String? _validateToken(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Please enter the reset token.';
    }

    return _fieldErrors['token'];
  }

  String? _validatePassword(String? value) {
    if (value == null || value.isEmpty) {
      return 'Please enter a new password.';
    }

    if (value.length < 8) {
      return 'Password must contain at least 8 characters.';
    }

    return _fieldErrors['new_password'];
  }

  String? _validateConfirm(String? value) {
    if (value == null || value.isEmpty) {
      return 'Please confirm your new password.';
    }

    if (value != _passwordController.text) {
      return 'Passwords do not match.';
    }

    return _fieldErrors['new_password_confirm'];
  }

  void _clearFieldError(String field) {
    setState(() {
      _fieldErrors.remove(field);

      if (field == 'new_password') {
        _fieldErrors.remove('new_password_confirm');
      }

      _errorMessage = null;
    });
  }

  void _showUncertainOutcome() {
    setState(() {
      _outcomeUncertain = true;
      _errorMessage =
          'We could not confirm whether your password changed. '
          'Do not submit these details again. '
          'Use Back to Reset Email, then Back to Sign In, '
          'and try signing in with the new password. '
          'If that does not work, request new reset instructions.';
    });
  }

  Future<void> _submitReset() async {
    if (_isBusy || _result != null || _outcomeUncertain) {
      return;
    }

    setState(() {
      _obscureToken = true;
      _obscurePassword = true;
      _obscureConfirm = true;
      _fieldErrors.clear();
      _errorMessage = null;
    });

    final isValid = _formKey.currentState?.validate() ?? false;

    if (!isValid) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      _isSubmitting = true;
    });

    try {
      final result = await context.read<AuthService>().confirmPasswordReset(
        uid: _uidController.text,
        token: _tokenController.text,
        newPassword: _passwordController.text,
        newPasswordConfirm: _confirmController.text,
      );

      if (!mounted) {
        return;
      }

      _uidController.clear();
      _tokenController.clear();
      _passwordController.clear();
      _confirmController.clear();

      setState(() {
        _result = result;
        _obscureToken = true;
        _obscurePassword = true;
        _obscureConfirm = true;
      });
    } on SessionStorageException {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage =
            'This device could not safely prepare saved sign-in data. '
            'The password-reset request was not sent. Please retry.';
      });
    } on ApiException catch (error) {
      if (!mounted) {
        return;
      }

      final status = error.statusCode;

      if (status == 400) {
        const knownFields = {
          'uid',
          'token',
          'new_password',
          'new_password_confirm',
        };

        final mappedErrors = <String, String>{};

        for (final field in knownFields) {
          final message = error.firstErrorFor(field);

          if (message != null) {
            mappedErrors[field] = message;
          }
        }

        final hasOtherErrors = error.fieldErrors.keys.any(
          (field) => !knownFields.contains(field),
        );

        setState(() {
          _fieldErrors
            ..clear()
            ..addAll(mappedErrors);

          _errorMessage = mappedErrors.isEmpty || hasOtherErrors
              ? error.userMessage
              : null;
        });

        _formKey.currentState?.validate();
      } else if (status == null ||
          status >= 500 ||
          (status >= 200 && status < 300)) {
        _showUncertainOutcome();
      } else {
        setState(() {
          _errorMessage = error.userMessage;
        });
      }
    } catch (_) {
      if (!mounted) {
        return;
      }

      _showUncertainOutcome();
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  Future<void> _retryCleanup() async {
    final result = _result;

    if (_isBusy || result == null || result.localTokensCleared) {
      return;
    }

    setState(() {
      _isCleaningUp = true;
    });

    try {
      final cleared = await context
          .read<AuthService>()
          .retryPasswordResetTokenCleanup();

      if (!mounted) {
        return;
      }

      setState(() {
        _result = PasswordResetResult(
          message: result.message,
          localTokensCleared: cleared,
        );
      });
    } catch (_) {
      // The existing cleanup warning remains visible.
      // Do not expose exception details or resubmit the reset.
    } finally {
      if (mounted) {
        setState(() {
          _isCleaningUp = false;
        });
      }
    }
  }

  void _backToResetEmail() {
    if (_isBusy || _result != null) {
      return;
    }

    Navigator.of(context).pop<bool>();
  }

  void _continueToSignIn() {
    if (_isBusy || _result?.localTokensCleared != true) {
      return;
    }

    Navigator.of(context).pop<bool>(true);
  }

  void _returnWithoutCleanup() {
    if (_isBusy || _result?.localTokensCleared != false) {
      return;
    }

    // The password reset succeeded, but local token
    // cleanup was not completed.
    Navigator.of(context).pop<bool>(true);
  }

  Widget _buildPanel({
    required Key panelKey,
    required String message,
    required bool isError,
  }) {
    final colors = Theme.of(context).colorScheme;
    final foreground = isError
        ? colors.onErrorContainer
        : colors.onSecondaryContainer;

    return Semantics(
      liveRegion: true,
      child: Container(
        key: panelKey,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isError ? colors.errorContainer : colors.secondaryContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              isError ? Icons.error_outline : Icons.info_outline,
              color: foreground,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(message, style: TextStyle(color: foreground)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildField({
    required String name,
    required String label,
    required TextEditingController controller,
    required String? Function(String?) validator,
    required IconData icon,
    bool? obscureText,
    VoidCallback? toggleVisibility,
  }) {
    final locked = _isBusy || _outcomeUncertain;
    final isPassword = name == 'new_password' || name == 'new_password_confirm';

    return TextFormField(
      key: Key('reset_${name}_field'),
      controller: controller,
      enabled: !locked,
      obscureText: obscureText ?? false,
      keyboardType: obscureText == null
          ? TextInputType.text
          : TextInputType.visiblePassword,
      textInputAction: name == 'new_password_confirm'
          ? TextInputAction.done
          : TextInputAction.next,
      textCapitalization: TextCapitalization.none,
      autocorrect: false,
      enableSuggestions: false,
      autofillHints: isPassword ? const [AutofillHints.newPassword] : null,
      onChanged: (_) => _clearFieldError(name),
      decoration: InputDecoration(
        labelText: label,
        errorMaxLines: 3,
        helperText: name == 'new_password'
            ? 'Use at least 8 characters. Additional security checks may apply.'
            : null,
        helperMaxLines: 2,
        prefixIcon: Icon(icon),
        suffixIcon: toggleVisibility == null
            ? null
            : IconButton(
                key: Key('reset_${name}_visibility'),
                onPressed: locked ? null : toggleVisibility,
                tooltip:
                    '${obscureText == true ? 'Show' : 'Hide'} '
                    '${label.toLowerCase()}',
                icon: Icon(
                  obscureText == true
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                ),
              ),
      ),
      validator: validator,
    );
  }

  Widget _buildForm(BuildContext context) {
    final theme = Theme.of(context);

    return Form(
      key: _formKey,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Icon(
            Icons.lock_reset_outlined,
            size: 72,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(height: 20),
          Text(
            'Reset Password',
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Copy the UID and token from your password-reset '
            'email, then choose a new password.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 28),
          _buildField(
            name: 'uid',
            label: 'UID',
            controller: _uidController,
            validator: _validateUid,
            icon: Icons.badge_outlined,
          ),
          const SizedBox(height: 16),
          _buildField(
            name: 'token',
            label: 'Reset token',
            controller: _tokenController,
            validator: _validateToken,
            icon: Icons.key_outlined,
            obscureText: _obscureToken,
            toggleVisibility: () {
              setState(() {
                _obscureToken = !_obscureToken;
              });
            },
          ),
          const SizedBox(height: 16),
          _buildField(
            name: 'new_password',
            label: 'New password',
            controller: _passwordController,
            validator: _validatePassword,
            icon: Icons.lock_outline,
            obscureText: _obscurePassword,
            toggleVisibility: () {
              setState(() {
                _obscurePassword = !_obscurePassword;
              });
            },
          ),
          const SizedBox(height: 16),
          _buildField(
            name: 'new_password_confirm',
            label: 'Confirm new password',
            controller: _confirmController,
            validator: _validateConfirm,
            icon: Icons.lock_reset_outlined,
            obscureText: _obscureConfirm,
            toggleVisibility: () {
              setState(() {
                _obscureConfirm = !_obscureConfirm;
              });
            },
          ),
          if (_errorMessage != null) ...[
            const SizedBox(height: 20),
            _buildPanel(
              panelKey: const Key('reset_error_message'),
              message: _errorMessage!,
              isError: true,
            ),
          ],
          const SizedBox(height: 24),
          FilledButton.icon(
            key: const Key('reset_submit_button'),
            onPressed: _isBusy || _outcomeUncertain ? null : _submitReset,
            icon: _isSubmitting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      semanticsLabel: 'Resetting password',
                    ),
                  )
                : const Icon(Icons.lock_reset_outlined),
            label: Text(_isSubmitting ? 'Resetting...' : 'Reset Password'),
          ),
          const SizedBox(height: 12),
          TextButton.icon(
            key: const Key('reset_back_button'),
            onPressed: _isBusy ? null : _backToResetEmail,
            icon: const Icon(Icons.arrow_back),
            label: const Text('Back to Reset Email'),
          ),
        ],
      ),
    );
  }

  Widget _buildSuccess(BuildContext context) {
    final result = _result!;
    final theme = Theme.of(context);

    return Column(
      key: const Key('reset_success_state'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(
          Icons.check_circle_outline,
          size: 88,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: 24),
        Text(
          'Password Reset Successful',
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 16),
        Text(result.message, textAlign: TextAlign.center),
        if (!result.localTokensCleared) ...[
          const SizedBox(height: 20),
          _buildPanel(
            panelKey: const Key('reset_cleanup_warning'),
            message:
                'Your password was reset, but this device could '
                'not remove previous sign-in data. Try device '
                'cleanup again. If it keeps failing, you can '
                'return to Sign In, but previous sign-in data '
                'may still remain on this device.',
            isError: false,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const Key('reset_cleanup_retry_button'),
            onPressed: _isBusy ? null : _retryCleanup,
            icon: _isCleaningUp
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      semanticsLabel: 'Cleaning up sign-in data',
                    ),
                  )
                : const Icon(Icons.refresh),
            label: Text(
              _isCleaningUp ? 'Cleaning up...' : 'Retry Device Cleanup',
            ),
          ),
          const SizedBox(height: 12),
          TextButton.icon(
            key: const Key('reset_cleanup_exit_button'),
            onPressed: _isBusy ? null : _returnWithoutCleanup,
            icon: const Icon(Icons.login),
            label: const Text('Return to Sign In Without Cleanup'),
          ),
        ],
        const SizedBox(height: 24),
        FilledButton.icon(
          key: const Key('reset_continue_button'),
          onPressed: _isBusy || !result.localTokensCleared
              ? null
              : _continueToSignIn,
          icon: const Icon(Icons.login),
          label: const Text('Continue to Sign In'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final VoidCallback? backAction;

    if (_isBusy) {
      backAction = null;
    } else if (_result == null) {
      backAction = _backToResetEmail;
    } else if (_result!.localTokensCleared) {
      backAction = _continueToSignIn;
    } else {
      backAction = null;
    }

    return PopScope<bool>(
      canPop: !_isBusy && _result == null,
      child: Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          backgroundColor: Colors.white,
          title: const Text('RoadAssist'),
          leading: IconButton(
            onPressed: backAction,
            tooltip: _result == null
                ? 'Back to Reset Email'
                : 'Continue to Sign In',
            icon: const Icon(Icons.arrow_back),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: _result == null
                    ? _buildForm(context)
                    : _buildSuccess(context),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
