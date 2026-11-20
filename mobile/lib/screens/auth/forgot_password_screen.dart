import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/api_exception.dart';
import '../../services/auth_service.dart';
import 'reset_password_screen.dart';

class ForgotPasswordScreen extends StatefulWidget {
  const ForgotPasswordScreen({this.initialEmail = '', super.key});

  final String initialEmail;

  @override
  State<ForgotPasswordScreen> createState() => _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends State<ForgotPasswordScreen> {
  final _formKey = GlobalKey<FormState>();

  late final TextEditingController _emailController;

  bool _isSubmitting = false;

  bool _isOpeningReset = false;

  bool get _isBusy => _isSubmitting || _isOpeningReset;

  String? _emailError;
  String? _errorMessage;
  String? _informationMessage;

  @override
  void initState() {
    super.initState();

    _emailController = TextEditingController(text: widget.initialEmail.trim());
  }

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  String? _validateEmail(String? value) {
    final email = value?.trim() ?? '';

    if (email.isEmpty) {
      return 'Please enter your email address.';
    }

    final emailPattern = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

    if (!emailPattern.hasMatch(email)) {
      return 'Please enter a valid email address.';
    }

    return _emailError;
  }

  void _clearMessages() {
    if (_emailError == null &&
        _errorMessage == null &&
        _informationMessage == null) {
      return;
    }

    setState(() {
      _emailError = null;
      _errorMessage = null;
      _informationMessage = null;
    });
  }

  Future<void> _sendResetEmail() async {
    if (_isBusy) {
      return;
    }

    setState(() {
      _emailError = null;
      _errorMessage = null;
      _informationMessage = null;
    });

    final isValid = _formKey.currentState?.validate() ?? false;

    if (!isValid) {
      return;
    }

    final email = _emailController.text.trim();

    FocusScope.of(context).unfocus();

    setState(() {
      _isSubmitting = true;
    });

    try {
      final authService = context.read<AuthService>();

      final message = await authService.requestPasswordReset(email: email);

      if (!mounted) {
        return;
      }

      setState(() {
        _informationMessage = message;
      });
    } on ApiException catch (error) {
      if (!mounted) {
        return;
      }

      final emailError = error.firstErrorFor('email');

      setState(() {
        _emailError = emailError;
        _errorMessage = emailError == null ? error.userMessage : null;
      });

      _formKey.currentState?.validate();
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage =
            'We could not request password-reset instructions. '
            'Please try again.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  Future<void> _openResetDetails() async {
    if (_isBusy) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      _isOpeningReset = true;
    });

    final didReset = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (context) => const ResetPasswordScreen(),
      ),
    );

    if (!mounted) {
      return;
    }

    setState(() {
      _isOpeningReset = false;
    });

    if (didReset == true) {
      Navigator.of(context).pop<bool>(true);
    }
  }

  void _returnToSignIn() {
    if (_isBusy) {
      return;
    }

    Navigator.of(context).pop<bool>();
  }

  Widget _buildMessagePanel({
    required Key panelKey,
    required String message,
    required bool isError,
  }) {
    final colors = Theme.of(context).colorScheme;

    final backgroundColor = isError
        ? colors.errorContainer
        : colors.secondaryContainer;

    final foregroundColor = isError
        ? colors.onErrorContainer
        : colors.onSecondaryContainer;

    return Semantics(
      liveRegion: true,
      child: Container(
        key: panelKey,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              isError ? Icons.error_outline : Icons.info_outline,
              color: foregroundColor,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(message, style: TextStyle(color: foregroundColor)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return PopScope<bool>(
      canPop: !_isBusy,
      child: Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          backgroundColor: Colors.white,
          title: const Text('RoadAssist'),
          leading: IconButton(
            onPressed: _isBusy ? null : _returnToSignIn,
            tooltip: 'Back to Sign In',
            icon: const Icon(Icons.arrow_back),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Form(
                  key: _formKey,
                  autovalidateMode: AutovalidateMode.onUserInteraction,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        Icons.lock_reset_outlined,
                        size: 72,
                        color: colors.primary,
                      ),
                      const SizedBox(height: 20),
                      Text(
                        'Forgot Password?',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Enter your account email to request '
                        'password-reset instructions.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 28),

                      TextFormField(
                        key: const Key('forgot_password_email_field'),
                        controller: _emailController,
                        enabled: !_isBusy,
                        keyboardType: TextInputType.emailAddress,
                        textInputAction: TextInputAction.done,
                        textCapitalization: TextCapitalization.none,
                        autocorrect: false,
                        enableSuggestions: false,
                        autofillHints: const [AutofillHints.email],
                        onChanged: (_) => _clearMessages(),
                        decoration: const InputDecoration(
                          labelText: 'Email address',
                          prefixIcon: Icon(Icons.email_outlined),
                        ),
                        validator: _validateEmail,
                      ),

                      if (_informationMessage != null) ...[
                        const SizedBox(height: 20),
                        _buildMessagePanel(
                          panelKey: const Key(
                            'forgot_password_information_message',
                          ),
                          message: _informationMessage!,
                          isError: false,
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          key: const Key('forgot_password_enter_reset_button'),
                          onPressed: _isBusy ? null : _openResetDetails,
                          icon: const Icon(Icons.lock_reset_outlined),
                          label: const Text('Enter Reset Details'),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Check your inbox and spam folder. '
                          'If no email arrives, check the '
                          'address before trying again.',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],

                      if (_errorMessage != null) ...[
                        const SizedBox(height: 20),
                        _buildMessagePanel(
                          panelKey: const Key('forgot_password_error_message'),
                          message: _errorMessage!,
                          isError: true,
                        ),
                      ],

                      const SizedBox(height: 24),

                      FilledButton.icon(
                        key: const Key('forgot_password_submit_button'),
                        onPressed: _isBusy ? null : _sendResetEmail,
                        icon: _isSubmitting
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  semanticsLabel: 'Requesting reset email',
                                ),
                              )
                            : const Icon(Icons.forward_to_inbox_outlined),
                        label: Text(
                          _isSubmitting ? 'Sending...' : 'Send Reset Email',
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (_informationMessage == null)
                        TextButton(
                          key: const Key(
                            'forgot_password_existing_details_button',
                          ),
                          onPressed: _isBusy ? null : _openResetDetails,
                          child: const Text('Already have reset details?'),
                        ),
                      const SizedBox(height: 12),
                      TextButton.icon(
                        key: const Key('forgot_password_back_button'),
                        onPressed: _isBusy ? null : _returnToSignIn,
                        icon: const Icon(Icons.arrow_back),
                        label: const Text('Back to Sign In'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
