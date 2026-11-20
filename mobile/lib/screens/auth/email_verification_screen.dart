import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/api_exception.dart';
import '../../services/auth_service.dart';

class EmailVerificationScreen extends StatefulWidget {
  const EmailVerificationScreen({required this.email, super.key});

  final String email;

  @override
  State<EmailVerificationScreen> createState() =>
      _EmailVerificationScreenState();
}

class _EmailVerificationScreenState extends State<EmailVerificationScreen> {
  final _formKey = GlobalKey<FormState>();

  final _uidController = TextEditingController();
  final _tokenController = TextEditingController();

  bool _isVerifying = false;
  bool _isResending = false;
  bool _isVerified = false;
  bool _obscureToken = true;

  String? _errorMessage;
  String? _resendMessage;
  String? _successMessage;

  bool get _isBusy => _isVerifying || _isResending;

  @override
  void dispose() {
    _uidController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  String _maskEmail(String email) {
    final trimmedEmail = email.trim();
    final atIndex = trimmedEmail.indexOf('@');

    if (atIndex <= 0 || atIndex == trimmedEmail.length - 1) {
      return 'your email address';
    }

    final localPart = trimmedEmail.substring(0, atIndex);
    final domain = trimmedEmail.substring(atIndex + 1);

    if (localPart.length == 1) {
      return '${localPart[0]}*@$domain';
    }

    final remainingCharacters = localPart.length - 1;
    final maskLength = remainingCharacters > 5 ? 5 : remainingCharacters;
    final mask = List.filled(maskLength, '*').join();

    return '${localPart[0]}$mask@$domain';
  }

  String? _validateUid(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Please enter the UID from your email.';
    }

    return null;
  }

  String? _validateToken(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Please enter the verification token.';
    }

    return null;
  }

  void _clearError() {
    if (_errorMessage == null) {
      return;
    }

    setState(() {
      _errorMessage = null;
    });
  }

  Future<void> _verifyAccount() async {
    if (_isBusy || _isVerified) {
      return;
    }

    setState(() {
      _errorMessage = null;
      _resendMessage = null;
    });

    final isValid = _formKey.currentState?.validate() ?? false;

    if (!isValid) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      _isVerifying = true;
    });

    final authService = context.read<AuthService>();

    try {
      final message = await authService.verifyEmail(
        uid: _uidController.text,
        token: _tokenController.text,
      );

      if (!mounted) {
        return;
      }

      _uidController.clear();
      _tokenController.clear();

      setState(() {
        _isVerified = true;
        _obscureToken = true;
        _successMessage = message;
      });
    } on ApiException catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage = error.userMessage;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage =
            'Verification could not be completed. '
            'Please try again.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isVerifying = false;
        });
      }
    }
  }

  Future<void> _resendVerificationEmail() async {
    if (_isBusy || _isVerified) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      _isResending = true;
      _errorMessage = null;
      _resendMessage = null;
    });

    final authService = context.read<AuthService>();

    try {
      final message = await authService.resendVerification(email: widget.email);

      if (!mounted) {
        return;
      }

      setState(() {
        _resendMessage = message;
      });
    } on ApiException catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage = error.userMessage;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage =
            'The verification email could not be requested. '
            'Please try again.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isResending = false;
        });
      }
    }
  }

  void _returnToLogin() {
    if (_isBusy) {
      return;
    }

    Navigator.of(context).pop();
  }

  Widget _buildErrorPanel(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Container(
      key: const Key('verification_error_message'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, color: colors.onErrorContainer),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _errorMessage!,
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResendMessagePanel(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Container(
      key: const Key('verification_resend_message'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, color: colors.onSecondaryContainer),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _resendMessage!,
              style: TextStyle(color: colors.onSecondaryContainer),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVerificationForm(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Form(
      key: _formKey,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Icon(
            Icons.mark_email_unread_outlined,
            size: 72,
            color: colors.primary,
          ),
          const SizedBox(height: 20),
          Text(
            'Check your email',
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            'Email verification for:',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),

          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.alternate_email, color: colors.onPrimaryContainer),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    _maskEmail(widget.email),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: colors.onPrimaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),

          Text(
            'Open the RoadAssist email and copy '
            'the UID and verification token '
            'exactly as shown.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 28),

          TextFormField(
            key: const Key('verification_uid_field'),
            controller: _uidController,
            enabled: !_isVerifying,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.next,
            textCapitalization: TextCapitalization.none,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => _clearError(),
            decoration: const InputDecoration(
              labelText: 'UID',
              hintText: 'Paste the UID from your email',
              prefixIcon: Icon(Icons.badge_outlined),
            ),
            validator: _validateUid,
          ),
          const SizedBox(height: 16),

          TextFormField(
            key: const Key('verification_token_field'),
            controller: _tokenController,
            enabled: !_isVerifying,
            obscureText: _obscureToken,
            keyboardType: TextInputType.visiblePassword,
            textInputAction: TextInputAction.done,
            textCapitalization: TextCapitalization.none,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => _clearError(),
            onFieldSubmitted: (_) {
              if (!_isBusy) {
                _verifyAccount();
              }
            },
            decoration: InputDecoration(
              labelText: 'Verification token',
              hintText: 'Paste the token from your email',
              prefixIcon: const Icon(Icons.key_outlined),
              suffixIcon: IconButton(
                onPressed: _isVerifying
                    ? null
                    : () {
                        setState(() {
                          _obscureToken = !_obscureToken;
                        });
                      },
                tooltip: _obscureToken
                    ? 'Show verification token'
                    : 'Hide verification token',
                icon: Icon(
                  _obscureToken
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                ),
              ),
            ),
            validator: _validateToken,
          ),

          if (_resendMessage != null) ...[
            const SizedBox(height: 18),
            _buildResendMessagePanel(context),
          ],
          if (_errorMessage != null) ...[
            const SizedBox(height: 18),
            _buildErrorPanel(context),
          ],

          const SizedBox(height: 24),

          FilledButton.icon(
            key: const Key('verification_submit_button'),
            onPressed: _isBusy ? null : _verifyAccount,
            icon: _isVerifying
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.verified_user_outlined),
            label: Text(_isVerifying ? 'Verifying...' : 'Verify Account'),
          ),

          const SizedBox(height: 12),

          OutlinedButton.icon(
            key: const Key('verification_resend_button'),
            onPressed: _isBusy ? null : _resendVerificationEmail,
            icon: _isResending
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.forward_to_inbox_outlined),
            label: Text(
              _isResending ? 'Sending...' : 'Resend Verification Email',
            ),
          ),

          const SizedBox(height: 8),

          TextButton.icon(
            onPressed: _isBusy ? null : _returnToLogin,
            icon: const Icon(Icons.arrow_back),
            label: const Text('Already verified? Sign In'),
          ),
        ],
      ),
    );
  }

  Widget _buildSuccessState(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Column(
      key: const Key('verification_success_state'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.verified_outlined, size: 88, color: colors.primary),
        const SizedBox(height: 24),
        Text(
          'Email verified successfully',
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Your RoadAssist account is ready.',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        if (_successMessage != null) ...[
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.check_circle_outline,
                  color: colors.onPrimaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _successMessage!,
                    style: TextStyle(color: colors.onPrimaryContainer),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 28),
        FilledButton.icon(
          onPressed: _returnToLogin,
          icon: const Icon(Icons.login),
          label: const Text('Continue to Sign In'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        title: const Text('RoadAssist'),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: _isVerified
                  ? _buildSuccessState(context)
                  : _buildVerificationForm(context),
            ),
          ),
        ),
      ),
    );
  }
}
