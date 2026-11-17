"""Phase 5E: authenticated Driver/Provider profile editing and email changes.

An email change is available only to an account whose existing email is
verified. A password and possession of the NEW mailbox are both required.
The existing login email is kept until a one-time code is confirmed.

The confirmation is intentionally authenticated. This avoids a second
unauthenticated account-recovery system and binds confirmation to the signed-in
account. The email contains an in-app code rather than a browser/deep link.
"""

import secrets
from datetime import timedelta

from django.contrib.auth import get_user_model
from django.contrib.auth.validators import UnicodeUsernameValidator
from django.db import IntegrityError, transaction
from django.utils import timezone
from django.utils.crypto import salted_hmac
from rest_framework import serializers, status
from rest_framework.permissions import IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView
from rest_framework_simplejwt.token_blacklist.models import (
    BlacklistedToken,
    OutstandingToken,
)

from .email_utils import EmailDeliveryError, deliver_email
from .models import PendingEmailChange

User = get_user_model()
CODE_EXPIRY = timedelta(minutes=15)
REQUEST_COOLDOWN = timedelta(seconds=60)
MAX_FAILED_ATTEMPTS = 5


def _eligible(user):
    return (
        user.is_authenticated
        and user.is_active
        and user.is_email_verified
        and user.role in {User.Role.DRIVER, User.Role.PROVIDER}
    )


def _not_eligible_response():
    return Response(
        {"detail": "A verified Driver or Provider account is required."},
        status=status.HTTP_403_FORBIDDEN,
    )


class AccountDetailsSerializer(serializers.ModelSerializer):
    username = serializers.CharField(
        max_length=150,
        allow_blank=False,
        trim_whitespace=True,
        validators=[UnicodeUsernameValidator()],
    )
    phone_number = serializers.CharField(
        max_length=20,
        allow_blank=False,
        trim_whitespace=True,
    )

    class Meta:
        model = User
        fields = ("username", "phone_number")

    def validate_username(self, value):
        username = value.strip()
        if not username:
            raise serializers.ValidationError("A username is required.")
        existing = User.objects.filter(username__iexact=username)
        if self.instance is not None:
            existing = existing.exclude(pk=self.instance.pk)
        if existing.exists():
            raise serializers.ValidationError(
                "A user with this username already exists."
            )
        return username

    def validate_phone_number(self, value):
        if not value.strip():
            raise serializers.ValidationError("A phone number is required.")
        return value.strip()


class EmailChangeRequestSerializer(serializers.Serializer):
    new_email = serializers.EmailField(max_length=254)
    current_password = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )

    def validate_new_email(self, value):
        return value.strip().lower()


class EmailChangeConfirmSerializer(serializers.Serializer):
    code = serializers.RegexField(r"^[0-9]{8}$", trim_whitespace=True)


class AccountDetailsView(APIView):
    permission_classes = [IsAuthenticated]

    def get(self, request):
        if not _eligible(request.user):
            return _not_eligible_response()
        return Response(AccountDetailsSerializer(request.user).data)

    def patch(self, request):
        if not _eligible(request.user):
            return _not_eligible_response()

        # Only username and phone are editable here. Email has its own
        # verified-change workflow; identity, role, and credentials stay fixed.
        if not isinstance(request.data, dict):
            return Response(
                {"detail": "Expected an object of profile fields."},
                status=status.HTTP_400_BAD_REQUEST,
            )
        unexpected = set(request.data) - {"username", "phone_number"}
        if unexpected:
            return Response(
                {"detail": "Unsupported account field."},
                status=status.HTTP_400_BAD_REQUEST,
            )
        if not request.data:
            return Response(
                {"detail": "Supply at least one account field."},
                status=status.HTTP_400_BAD_REQUEST,
            )

        serializer = AccountDetailsSerializer(
            request.user,
            data=request.data,
            partial=True,
        )
        serializer.is_valid(raise_exception=True)
        serializer.save()
        return Response(
            {"message": "Account details updated.", "details": serializer.data},
            status=status.HTTP_200_OK,
        )


class EmailChangeRequestView(APIView):
    permission_classes = [IsAuthenticated]

    def post(self, request):
        if not _eligible(request.user):
            return _not_eligible_response()

        serializer = EmailChangeRequestSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        new_email = serializer.validated_data["new_email"]
        current_password = serializer.validated_data["current_password"]

        # Current-password reauthentication is mandatory even with an
        # otherwise valid JWT. Never log, persist, or echo the password.
        if not request.user.check_password(current_password):
            return Response(
                {"current_password": ["Incorrect current password."]},
                status=status.HTTP_400_BAD_REQUEST,
            )
        if new_email.casefold() == request.user.email.casefold():
            return Response(
                {"new_email": ["Enter a different email address."]},
                status=status.HTTP_400_BAD_REQUEST,
            )
        if User.objects.filter(email__iexact=new_email).exists():
            return Response(
                {"new_email": ["This email address is already registered."]},
                status=status.HTTP_400_BAD_REQUEST,
            )

        # Lock the account so simultaneous requests cannot both become the
        # latest code. A failed delivery rolls back the pending code.
        with transaction.atomic():
            user = User.objects.select_for_update().get(pk=request.user.pk)
            if not _eligible(user):
                return _not_eligible_response()
            if not user.check_password(current_password):
                return Response(
                    {"current_password": ["Incorrect current password."]},
                    status=status.HTTP_400_BAD_REQUEST,
                )
            if (
                new_email.casefold() == user.email.casefold()
                or User.objects.filter(email__iexact=new_email).exists()
            ):
                return Response(
                    {"new_email": ["This email address cannot be used."]},
                    status=status.HTTP_400_BAD_REQUEST,
                )

            now = timezone.now()
            pending = PendingEmailChange.objects.filter(user=user).first()
            if pending and now - pending.requested_at < REQUEST_COOLDOWN:
                return Response(
                    {"detail": "Please wait before requesting another code."},
                    status=status.HTTP_429_TOO_MANY_REQUESTS,
                )

            code = f"{secrets.randbelow(100_000_000):08d}"
            digest = salted_hmac(
                "accounts.email_change.code", f"{user.pk}:{code}"
            ).hexdigest()
            password_stamp = salted_hmac(
                "accounts.email_change.password",
                f"{user.pk}:{user.password}",
            ).hexdigest()
            PendingEmailChange.objects.update_or_create(
                user=user,
                defaults={
                    "new_email": new_email,
                    "original_email": user.email,
                    "password_stamp": password_stamp,
                    "code_digest": digest,
                    "requested_at": now,
                    "failed_attempts": 0,
                },
            )

            try:
                deliver_email(
                    subject="RoadAssist - Confirm your new email",
                    message=(
                        f"Hello {user.username},\n\n"
                        "A change to your verified RoadAssist email was requested.\n"
                        "Enter this one-time code in your signed-in RoadAssist app:\n\n"
                        f"{code}\n\n"
                        "The code expires in 15 minutes and may be used once.\n"
                        "Your existing registered email stays unchanged until "
                        "you confirm this code.\n\n"
                        "If you did not request this change, do not share the "
                        "code and consider changing your password."
                    ),
                    recipient_email=new_email,
                )
            except EmailDeliveryError:
                # Atomic rollback restores the old pending request (if any).
                transaction.set_rollback(True)
                return Response(
                    {"detail": "Could not send a verification code. Try again later."},
                    status=status.HTTP_503_SERVICE_UNAVAILABLE,
                )

        return Response(
            {"message": "A verification code was sent to the new email."},
            status=status.HTTP_200_OK,
        )


class EmailChangeConfirmView(APIView):
    permission_classes = [IsAuthenticated]

    def post(self, request):
        if not _eligible(request.user):
            return _not_eligible_response()

        serializer = EmailChangeConfirmSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        submitted_code = serializer.validated_data["code"]

        try:
            with transaction.atomic():
                user = User.objects.select_for_update().get(pk=request.user.pk)
                if not _eligible(user):
                    return _not_eligible_response()

                pending = (
                    PendingEmailChange.objects.select_for_update()
                    .filter(
                        user=user,
                    )
                    .first()
                )
                if pending is None:
                    return Response(
                        {"detail": "No pending email change. Request a new code."},
                        status=status.HTTP_400_BAD_REQUEST,
                    )

                current_password_stamp = salted_hmac(
                    "accounts.email_change.password",
                    f"{user.pk}:{user.password}",
                ).hexdigest()
                if (
                    user.email.casefold() != pending.original_email.casefold()
                    or not secrets.compare_digest(
                        pending.password_stamp,
                        current_password_stamp,
                    )
                ):
                    pending.delete()
                    return Response(
                        {"detail": "Account security changed. Request a new code."},
                        status=status.HTTP_409_CONFLICT,
                    )

                if timezone.now() - pending.requested_at > CODE_EXPIRY:
                    pending.delete()
                    return Response(
                        {"detail": "The code expired. Request a new code."},
                        status=status.HTTP_400_BAD_REQUEST,
                    )

                if pending.failed_attempts >= MAX_FAILED_ATTEMPTS:
                    pending.delete()
                    return Response(
                        {"detail": "Too many attempts. Request a new code."},
                        status=status.HTTP_429_TOO_MANY_REQUESTS,
                    )

                received_digest = salted_hmac(
                    "accounts.email_change.code",
                    f"{user.pk}:{submitted_code}",
                ).hexdigest()
                if not secrets.compare_digest(
                    pending.code_digest,
                    received_digest,
                ):
                    pending.failed_attempts += 1
                    pending.save(update_fields=["failed_attempts"])
                    return Response(
                        {"code": ["Incorrect verification code."]},
                        status=status.HTTP_400_BAD_REQUEST,
                    )

                if (
                    User.objects.filter(email__iexact=pending.new_email)
                    .exclude(pk=user.pk)
                    .exists()
                ):
                    pending.delete()
                    return Response(
                        {"detail": "This email is no longer available."},
                        status=status.HTTP_409_CONFLICT,
                    )

                user.email = pending.new_email
                # This flag stays true throughout; we have verified
                # possession of the replacement mailbox before this save.
                user.save(update_fields=["email"])
                pending.delete()

                # Invalidate existing refresh credentials. Existing access
                # JWTs might survive until their normal short expiration.
                for token in OutstandingToken.objects.filter(user=user):
                    BlacklistedToken.objects.get_or_create(token=token)
        except IntegrityError:
            return Response(
                {"detail": "This email is no longer available."},
                status=status.HTTP_409_CONFLICT,
            )

        return Response(
            {
                "message": "Email changed successfully. Sign in with the new address.",
                "sign_in_again": True,
            },
            status=status.HTTP_200_OK,
        )
