from smtplib import SMTPException

from django.conf import settings
from django.contrib.auth.tokens import default_token_generator
from django.core.mail import send_mail
from django.utils.encoding import force_bytes
from django.utils.http import urlsafe_base64_encode

from .tokens import email_verification_token_generator


class EmailDeliveryError(Exception):
    """
    Safe application-level error for expected SMTP/network failures.

    The original SMTP exception must not be returned to API clients.
    """


def build_api_url(request, path):
    if request is not None:
        return request.build_absolute_uri(path)

    return f'http://127.0.0.1:8000{path}'


def deliver_email(subject, message, recipient_email):
    try:
        delivered_count = send_mail(
            subject=subject,
            message=message,
            from_email=settings.DEFAULT_FROM_EMAIL,
            recipient_list=[recipient_email],
            using='default',
        )
    except (SMTPException, OSError) as error:
        raise EmailDeliveryError(
            'The email could not be delivered.'
        ) from error

    if delivered_count != 1:
        raise EmailDeliveryError(
            'The email could not be delivered.'
        )


def send_verification_email(user, request=None):
    uid = urlsafe_base64_encode(force_bytes(user.pk))
    token = email_verification_token_generator.make_token(user)
    endpoint = build_api_url(
        request,
        '/api/auth/verify-email/',
    )

    message = (
        f'Hello {user.username},\n\n'
        'Thank you for registering with RoadAssist.\n'
        'Verify your email address before logging in.\n\n'
        f'Verification API endpoint: {endpoint}\n'
        f'UID: {uid}\n'
        f'Token: {token}\n\n'
        'Submit the UID and token to the verification endpoint.\n'
        'This verification information expires according to the '
        'configured security timeout.\n\n'
        'If you did not create this account, ignore this email.'
    )

    deliver_email(
        subject='RoadAssist - Verify your email address',
        message=message,
        recipient_email=user.email,
    )


def send_password_reset_email(user, request=None):
    uid = urlsafe_base64_encode(force_bytes(user.pk))
    token = default_token_generator.make_token(user)
    endpoint = build_api_url(
        request,
        '/api/auth/password-reset/confirm/',
    )

    message = (
        f'Hello {user.username},\n\n'
        'A password reset was requested for your RoadAssist '
        'account.\n\n'
        f'Password-reset API endpoint: {endpoint}\n'
        f'UID: {uid}\n'
        f'Token: {token}\n\n'
        'Submit the UID, token, and a new password to the '
        'password-reset confirmation endpoint.\n\n'
        'If you did not request this password reset, ignore '
        'this email.'
    )

    deliver_email(
        subject='RoadAssist - Password reset request',
        message=message,
        recipient_email=user.email,
    )