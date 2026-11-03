import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/session_controller.dart';
import 'register_screen.dart';
import 'email_verification_screen.dart';
import 'forgot_password_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();

  final _emailFieldKey = GlobalKey<FormFieldState<String>>();

  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();

  bool _obscurePassword = true;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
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

    return null;
  }

  String? _validatePassword(String? value) {
    if (value == null || value.isEmpty) {
      return 'Please enter your password.';
    }

    return null;
  }

  Future<void> _openForgotPassword() async {
    final session = context.read<SessionController>();

    if (session.isLoading) {
      return;
    }

    final initialEmail = _emailController.text.trim();

    session.clearError();
    FocusScope.of(context).unfocus();

    final didReset = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (context) => ForgotPasswordScreen(initialEmail: initialEmail),
      ),
    );

    if (!mounted || didReset != true) {
      return;
    }

    _passwordController.clear();

    setState(() {
      _obscurePassword = true;
    });

    session.clearError();
  }

  void _openEmailVerificationRecovery() {
    final session = context.read<SessionController>();

    if (session.isLoading) {
      return;
    }

    final isEmailValid = _emailFieldKey.currentState?.validate() ?? false;

    if (!isEmailValid) {
      return;
    }

    final email = _emailController.text.trim();

    session.clearError();
    FocusScope.of(context).unfocus();

    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => EmailVerificationScreen(email: email),
      ),
    );
  }

  Future<void> _submitLogin() async {
    final session = context.read<SessionController>();

    session.clearError();

    final isValid = _formKey.currentState?.validate() ?? false;

    if (!isValid) {
      return;
    }

    FocusScope.of(context).unfocus();

    await session.login(
      email: _emailController.text,
      password: _passwordController.text,
    );
  }

  String _logoutNoticeText(SessionLogoutResult result) {
    if (result.remoteRevocationConfirmed) {
      return 'Signed out on this device. '
          'The server confirmed revocation of this session\'s refresh token.';
    }

    return 'Signed out on this device. '
        'Server sign-out could not be confirmed.';
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    final colors = Theme.of(context).colorScheme;

    final logout = session.logoutResult;
    final isLogoutNotice = logout != null && logout.localCleanupVerified;

    final confirmedLogout = isLogoutNotice && logout.remoteRevocationConfirmed;

    final messageText = isLogoutNotice
        ? _logoutNoticeText(logout)
        : session.errorMessage;

    final messageBackground = isLogoutNotice
        ? confirmedLogout
              ? colors.primaryContainer
              : colors.tertiaryContainer
        : colors.errorContainer;

    final messageForeground = isLogoutNotice
        ? confirmedLogout
              ? colors.onPrimaryContainer
              : colors.onTertiaryContainer
        : colors.onErrorContainer;

    final messageIcon = isLogoutNotice
        ? confirmedLogout
              ? Icons.check_circle_outline
              : Icons.info_outline
        : Icons.error_outline;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      Icons.car_repair,
                      size: 72,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(height: 20),
                    Text(
                      'RoadAssist',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineMedium
                          ?.copyWith(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Sign in to continue',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 36),

                    TextFormField(
                      key: _emailFieldKey,
                      controller: _emailController,
                      keyboardType: TextInputType.emailAddress,
                      autofillHints: const [AutofillHints.email],
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(
                        labelText: 'Email address',
                        prefixIcon: Icon(Icons.email_outlined),
                      ),
                      validator: _validateEmail,
                    ),
                    const SizedBox(height: 16),

                    TextFormField(
                      controller: _passwordController,
                      obscureText: _obscurePassword,
                      autofillHints: const [AutofillHints.password],
                      textInputAction: TextInputAction.done,
                      onFieldSubmitted: (_) {
                        if (!session.isLoading) {
                          _submitLogin();
                        }
                      },
                      decoration: InputDecoration(
                        labelText: 'Password',
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                          onPressed: () {
                            setState(() {
                              _obscurePassword = !_obscurePassword;
                            });
                          },
                          tooltip: _obscurePassword
                              ? 'Show password'
                              : 'Hide password',
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                      validator: _validatePassword,
                    ),
                    const SizedBox(height: 12),

                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: const Key('login_forgot_password_button'),
                        onPressed: session.isLoading
                            ? null
                            : _openForgotPassword,
                        child: const Text('Forgot password?'),
                      ),
                    ),

                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        key: const Key('login_verification_recovery_button'),
                        onPressed: session.isLoading
                            ? null
                            : _openEmailVerificationRecovery,
                        icon: const Icon(Icons.mark_email_unread_outlined),
                        label: const Text('Need to verify your email?'),
                      ),
                    ),

                    if (session.errorMessage != null) ...[
                      const SizedBox(height: 8),
                      Semantics(
                        liveRegion: true,
                        child: Container(
                          key: Key(
                            isLogoutNotice
                                ? 'login_logout_notice'
                                : 'login_error_message',
                          ),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: messageBackground,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ExcludeSemantics(
                                child: Icon(
                                  messageIcon,
                                  color: messageForeground,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  messageText!,
                                  style: TextStyle(color: messageForeground),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],

                    const SizedBox(height: 20),

                    FilledButton(
                      onPressed: session.isLoading ? null : _submitLogin,
                      child: session.isLoading
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Sign In'),
                    ),

                    const SizedBox(height: 20),

                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      runSpacing: 4,
                      children: [
                        const Text(
                          'Don\'t have an account?',
                          textAlign: TextAlign.center,
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 48),
                          ),
                          onPressed: session.isLoading
                              ? null
                              : () {
                                  Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (context) =>
                                          const RegisterScreen(),
                                    ),
                                  );
                                },
                          child: const Text('Register'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
