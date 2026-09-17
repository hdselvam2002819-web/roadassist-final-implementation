from django.contrib.auth.tokens import PasswordResetTokenGenerator


class EmailVerificationTokenGenerator(PasswordResetTokenGenerator):
    key_salt = 'accounts.tokens.EmailVerificationTokenGenerator'

    def _make_hash_value(self, user, timestamp):
        return (
            f'{user.pk}'
            f'{user.password}'
            f'{timestamp}'
            f'{user.email}'
            f'{user.is_email_verified}'
        )


email_verification_token_generator = EmailVerificationTokenGenerator()