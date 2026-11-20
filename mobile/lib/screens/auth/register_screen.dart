import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/api_exception.dart';
import '../../services/auth_service.dart';
import 'email_verification_screen.dart';

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  final _formKey = GlobalKey<FormState>();

  final _usernameController = TextEditingController();
  final _emailController = TextEditingController();
  final _phoneController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmPasswordController = TextEditingController();

  final Map<String, String> _backendFieldErrors = {};

  String? _selectedRole;
  String? _roleError;
  String? _generalErrorMessage;
  String? _recoveryMessage;

  bool _obscurePassword = true;
  bool _obscureConfirmPassword = true;
  bool _isSubmitting = false;
  bool _registrationCompleted = false;

  @override
  void dispose() {
    _usernameController.dispose();
    _emailController.dispose();
    _phoneController.dispose();
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  String? _validateUsername(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Please enter a username.';
    }

    return _backendFieldErrors['username'];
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

    return _backendFieldErrors['email'];
  }

  String? _validatePhoneNumber(String? value) {
    final phoneNumber = value?.trim() ?? '';

    if (phoneNumber.isEmpty) {
      return 'Please enter your phone number.';
    }

    if (phoneNumber.length > 20) {
      return 'Phone number must not exceed 20 characters.';
    }

    return _backendFieldErrors['phone_number'];
  }

  String? _validatePassword(String? value) {
    if (_registrationCompleted) {
      return null;
    }

    if (value == null || value.isEmpty) {
      return 'Please enter a password.';
    }

    if (value.length < 8) {
      return 'Password must contain at least 8 characters.';
    }

    return _backendFieldErrors['password'];
  }

  String? _validateConfirmPassword(String? value) {
    if (_registrationCompleted) {
      return null;
    }

    if (value == null || value.isEmpty) {
      return 'Please confirm your password.';
    }

    if (value != _passwordController.text) {
      return 'Passwords do not match.';
    }

    return _backendFieldErrors['password_confirm'];
  }

  void _clearBackendFieldError(String fieldName) {
    final hasFieldError = _backendFieldErrors.containsKey(fieldName);

    if (!hasFieldError && _generalErrorMessage == null) {
      return;
    }

    setState(() {
      _backendFieldErrors.remove(fieldName);
      _generalErrorMessage = null;
    });
  }

  void _selectRole(String role) {
    if (_isSubmitting || _registrationCompleted) {
      return;
    }

    setState(() {
      _selectedRole = role;
      _roleError = null;
      _backendFieldErrors.remove('role');
      _generalErrorMessage = null;
    });
  }

  Future<void> _submitForm() async {
    if (_isSubmitting || _registrationCompleted) {
      return;
    }

    final hasSelectedRole = _selectedRole != null;

    setState(() {
      _backendFieldErrors.clear();
      _generalErrorMessage = null;
      _recoveryMessage = null;
      _roleError = hasSelectedRole
          ? null
          : 'Please choose how you will use RoadAssist.';
    });

    final isFormValid = _formKey.currentState?.validate() ?? false;

    if (!isFormValid || !hasSelectedRole) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      _isSubmitting = true;
      _obscurePassword = true;
      _obscureConfirmPassword = true;
    });

    final authService = context.read<AuthService>();

    try {
      await authService.register(
        username: _usernameController.text,
        email: _emailController.text,
        phoneNumber: _phoneController.text,
        role: _selectedRole!,
        password: _passwordController.text,
        passwordConfirm: _confirmPasswordController.text,
      );

      if (!mounted) {
        return;
      }

      final registrationEmail = _emailController.text.trim();

      _passwordController.clear();
      _confirmPasswordController.clear();

      setState(() {
        _obscurePassword = true;
        _obscureConfirmPassword = true;
        _registrationCompleted = true;
      });

      Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute<void>(
          builder: (context) =>
              EmailVerificationScreen(email: registrationEmail),
        ),
      );
    } on ApiException catch (error) {
      if (!mounted) {
        return;
      }

      const knownFields = {
        'username',
        'email',
        'phone_number',
        'role',
        'password',
        'password_confirm',
      };

      final mappedErrors = <String, String>{};

      for (final fieldName in knownFields) {
        final fieldError = error.firstErrorFor(fieldName);

        if (fieldError != null) {
          mappedErrors[fieldName] = fieldError;
        }
      }

      final hasUnmappedFieldError = error.fieldErrors.keys.any(
        (fieldName) => !knownFields.contains(fieldName),
      );

      final confirmsAccountCreation =
          error.statusCode == 503 &&
          error.userMessage.toLowerCase().contains('account was created');

      if (confirmsAccountCreation) {
        _passwordController.clear();
        _confirmPasswordController.clear();
      }

      setState(() {
        _backendFieldErrors
          ..clear()
          ..addAll(mappedErrors);

        _roleError = mappedErrors['role'];

        if (confirmsAccountCreation) {
          _obscurePassword = true;
          _obscureConfirmPassword = true;
          _registrationCompleted = true;
          _recoveryMessage =
              '${error.userMessage} '
              'Do not create the account again. '
              'Continue to email verification below, '
              'then request a new verification email.';
        } else if (error.statusCode == null) {
          _generalErrorMessage =
              '${error.userMessage} '
              'The registration status could not be '
              'confirmed. Avoid submitting repeatedly.';
        } else if (mappedErrors.isEmpty || hasUnmappedFieldError) {
          _generalErrorMessage = error.userMessage;
        }
      });

      if (!confirmsAccountCreation) {
        _formKey.currentState?.validate();
      }
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _generalErrorMessage =
            'The registration status could not be '
            'confirmed. Please avoid submitting '
            'repeatedly and try again later.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  void _continueToEmailVerification() {
    if (_isSubmitting || !_registrationCompleted || _recoveryMessage == null) {
      return;
    }

    final registrationEmail = _emailController.text.trim();

    if (registrationEmail.isEmpty) {
      return;
    }

    Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (context) => EmailVerificationScreen(email: registrationEmail),
      ),
    );
  }

  Widget _buildRoleOption({
    required String value,
    required String title,
    required String subtitle,
    required IconData icon,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isSelected = _selectedRole == value;
    final isLocked = _isSubmitting || _registrationCompleted;

    return Semantics(
      button: true,
      selected: isSelected,
      label: 'Select $title role',
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          key: Key('registration_${value}_role'),
          onTap: isLocked ? null : () => _selectRole(value),
          borderRadius: BorderRadius.circular(14),
          child: Ink(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isSelected ? colors.primaryContainer : colors.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: isSelected ? colors.primary : colors.outlineVariant,
                width: isSelected ? 2 : 1,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: isSelected
                        ? colors.primary
                        : colors.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    icon,
                    color: isSelected
                        ? colors.onPrimary
                        : colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: isSelected
                              ? colors.onPrimaryContainer
                              : colors.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: isSelected
                              ? colors.onPrimaryContainer
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Icon(
                  isSelected
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: isSelected ? colors.primary : colors.outline,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessagePanel({
    required Key key,
    required String message,
    required IconData icon,
    required Color backgroundColor,
    required Color foregroundColor,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: foregroundColor),
          const SizedBox(width: 10),
          Expanded(
            child: Text(message, style: TextStyle(color: foregroundColor)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isFormLocked = _isSubmitting || _registrationCompleted;

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        title: const Text('RoadAssist'),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Form(
                key: _formKey,
                autovalidateMode: AutovalidateMode.onUserInteraction,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(Icons.car_repair, size: 64, color: colors.primary),
                    const SizedBox(height: 16),
                    Text(
                      'Create your account',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Join RoadAssist as a driver or '
                      'service provider.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 32),

                    TextFormField(
                      key: const Key('registration_username_field'),
                      controller: _usernameController,
                      enabled: !isFormLocked,
                      keyboardType: TextInputType.text,
                      textInputAction: TextInputAction.next,
                      textCapitalization: TextCapitalization.none,
                      autocorrect: false,
                      autofillHints: const [AutofillHints.newUsername],
                      onChanged: (_) => _clearBackendFieldError('username'),
                      decoration: const InputDecoration(
                        labelText: 'Username',
                        prefixIcon: Icon(Icons.person_outline),
                      ),
                      validator: _validateUsername,
                    ),
                    const SizedBox(height: 16),

                    TextFormField(
                      key: const Key('registration_email_field'),
                      controller: _emailController,
                      enabled: !isFormLocked,
                      keyboardType: TextInputType.emailAddress,
                      textInputAction: TextInputAction.next,
                      textCapitalization: TextCapitalization.none,
                      autocorrect: false,
                      autofillHints: const [AutofillHints.email],
                      onChanged: (_) => _clearBackendFieldError('email'),
                      decoration: const InputDecoration(
                        labelText: 'Email address',
                        prefixIcon: Icon(Icons.email_outlined),
                      ),
                      validator: _validateEmail,
                    ),
                    const SizedBox(height: 16),

                    TextFormField(
                      key: const Key('registration_phone_field'),
                      controller: _phoneController,
                      enabled: !isFormLocked,
                      keyboardType: TextInputType.phone,
                      textInputAction: TextInputAction.next,
                      autofillHints: const [AutofillHints.telephoneNumber],
                      maxLength: 20,
                      onChanged: (_) => _clearBackendFieldError('phone_number'),
                      decoration: const InputDecoration(
                        labelText: 'Phone number',
                        prefixIcon: Icon(Icons.phone_outlined),
                      ),
                      validator: _validatePhoneNumber,
                    ),
                    const SizedBox(height: 8),

                    Text(
                      'Choose your role',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Select how you will use RoadAssist.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 12),

                    _buildRoleOption(
                      value: 'driver',
                      title: 'Driver',
                      subtitle: 'Request roadside assistance',
                      icon: Icons.directions_car_outlined,
                    ),
                    const SizedBox(height: 12),
                    _buildRoleOption(
                      value: 'provider',
                      title: 'Service Provider',
                      subtitle: 'Offer roadside services',
                      icon: Icons.home_repair_service_outlined,
                    ),

                    if (_roleError != null) ...[
                      const SizedBox(height: 8),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.error_outline,
                            size: 18,
                            color: colors.error,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _roleError!,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.error,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],

                    const SizedBox(height: 20),

                    TextFormField(
                      key: const Key('registration_password_field'),
                      controller: _passwordController,
                      enabled: !isFormLocked,
                      obscureText: _obscurePassword,
                      keyboardType: TextInputType.visiblePassword,
                      textInputAction: TextInputAction.next,
                      autocorrect: false,
                      enableSuggestions: false,
                      autofillHints: const [AutofillHints.newPassword],
                      onChanged: (_) {
                        _clearBackendFieldError('password');

                        if (_confirmPasswordController.text.isNotEmpty) {
                          _formKey.currentState?.validate();
                        }
                      },
                      decoration: InputDecoration(
                        labelText: 'Password',
                        helperText:
                            'Use at least 8 characters. '
                            'Additional security checks '
                            'may apply.',
                        helperMaxLines: 2,
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                          onPressed: isFormLocked
                              ? null
                              : () {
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
                    const SizedBox(height: 16),

                    TextFormField(
                      key: const Key('registration_confirm_password_field'),
                      controller: _confirmPasswordController,
                      enabled: !isFormLocked,
                      obscureText: _obscureConfirmPassword,
                      keyboardType: TextInputType.visiblePassword,
                      textInputAction: TextInputAction.done,
                      autocorrect: false,
                      enableSuggestions: false,
                      autofillHints: const [AutofillHints.newPassword],
                      onChanged: (_) =>
                          _clearBackendFieldError('password_confirm'),
                      onFieldSubmitted: (_) {
                        if (!isFormLocked) {
                          _submitForm();
                        }
                      },
                      decoration: InputDecoration(
                        labelText: 'Confirm password',
                        prefixIcon: const Icon(Icons.lock_reset_outlined),
                        suffixIcon: IconButton(
                          onPressed: isFormLocked
                              ? null
                              : () {
                                  setState(() {
                                    _obscureConfirmPassword =
                                        !_obscureConfirmPassword;
                                  });
                                },
                          tooltip: _obscureConfirmPassword
                              ? 'Show password'
                              : 'Hide password',
                          icon: Icon(
                            _obscureConfirmPassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                      validator: _validateConfirmPassword,
                    ),
                    const SizedBox(height: 20),

                    if (_generalErrorMessage != null) ...[
                      _buildMessagePanel(
                        key: const Key('registration_error_message'),
                        message: _generalErrorMessage!,
                        icon: Icons.error_outline,
                        backgroundColor: colors.errorContainer,
                        foregroundColor: colors.onErrorContainer,
                      ),
                      const SizedBox(height: 16),
                    ],

                    if (_recoveryMessage != null) ...[
                      _buildMessagePanel(
                        key: const Key('registration_recovery_message'),
                        message: _recoveryMessage!,
                        icon: Icons.mark_email_unread_outlined,
                        backgroundColor: colors.secondaryContainer,
                        foregroundColor: colors.onSecondaryContainer,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        key: const Key('registration_recovery_continue_button'),
                        onPressed: _isSubmitting
                            ? null
                            : _continueToEmailVerification,
                        icon: const Icon(Icons.mark_email_unread_outlined),
                        label: const Text('Continue to Email Verification'),
                      ),
                      const SizedBox(height: 16),
                    ],

                    FilledButton.icon(
                      key: const Key('registration_submit_button'),
                      onPressed: isFormLocked ? null : _submitForm,
                      icon: _isSubmitting
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              _registrationCompleted
                                  ? Icons.check_circle
                                  : Icons.person_add_alt_1,
                            ),
                      label: Text(
                        _isSubmitting
                            ? 'Creating account...'
                            : _registrationCompleted
                            ? 'Account Created'
                            : 'Create Account',
                      ),
                    ),
                    const SizedBox(height: 18),

                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text('Already have an account?'),
                        TextButton(
                          onPressed: _isSubmitting
                              ? null
                              : () {
                                  Navigator.of(context).pop();
                                },
                          child: const Text('Sign in'),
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
