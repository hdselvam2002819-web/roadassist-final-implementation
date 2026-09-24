import logging
from django.contrib.auth import get_user_model
from rest_framework import status
from rest_framework.permissions import AllowAny, IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView
from rest_framework.parsers import FormParser, MultiPartParser
from rest_framework_simplejwt.exceptions import TokenError
from rest_framework_simplejwt.settings import api_settings
from rest_framework_simplejwt.tokens import RefreshToken
from rest_framework_simplejwt.token_blacklist.models import (
    BlacklistedToken,
    OutstandingToken,
)

from .email_utils import (
    EmailDeliveryError,
    send_password_reset_email,
    send_verification_email,
)
from .serializers import (
    LoginSerializer,
    LogoutSerializer,
    PasswordResetConfirmSerializer,
    PasswordResetRequestSerializer,
    ProfileImageSerializer,
    RegisterSerializer,
    ResendVerificationSerializer,
    UserSerializer,
    VerifyEmailSerializer,
)


User = get_user_model()
logger = logging.getLogger(__name__)


class RegisterView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = RegisterSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        user = serializer.save()

        try:
            send_verification_email(
                user,
                request=request,
            )
        except EmailDeliveryError:
            logger.warning(
                'Verification email delivery failed for newly '
                'registered user id=%s.',
                user.pk,
            )

            return Response(
                {
                    'message': (
                        'Your account was created, but the '
                        'verification email could not be delivered. '
                        'Use resend verification and try again.'
                    ),
                    'user': UserSerializer(user).data,
                },
                status=status.HTTP_503_SERVICE_UNAVAILABLE,
            )

        return Response(
            {
                'message': (
                    'Registration successful. Verify your email '
                    'before logging in.'
                ),
                'user': UserSerializer(user).data,
            },
            status=status.HTTP_201_CREATED,
        )


class LoginView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = LoginSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        user = serializer.validated_data['user']
        refresh = RefreshToken.for_user(user)

        return Response(
            {
                'message': 'Login successful.',
                'user': UserSerializer(user).data,
                'access': str(refresh.access_token),
                'refresh': str(refresh),
            },
            status=status.HTTP_200_OK,
        )


class CurrentUserView(APIView):
    permission_classes = [IsAuthenticated]

    def get(self, request):
        return Response(
            UserSerializer(request.user).data,
            status=status.HTTP_200_OK,
        )


class LogoutView(APIView):
    permission_classes = [IsAuthenticated]

    def post(self, request):
        serializer = LogoutSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        refresh_token = serializer.validated_data['refresh']

        try:
            token = RefreshToken(refresh_token)
            token_user_id = token[api_settings.USER_ID_CLAIM]

            if str(token_user_id) != str(request.user.pk):
                return Response(
                    {'detail': 'Invalid refresh token.'},
                    status=status.HTTP_400_BAD_REQUEST,
                )

            token.blacklist()

        except (TokenError, KeyError):
            return Response(
                {'detail': 'Invalid or expired refresh token.'},
                status=status.HTTP_400_BAD_REQUEST,
            )

        return Response(
            {'message': 'Logout successful.'},
            status=status.HTTP_200_OK,
        )


class VerifyEmailView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = VerifyEmailSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        user = serializer.validated_data['user']

        if serializer.validated_data['already_verified']:
            return Response(
                {'message': 'Email address is already verified.'},
                status=status.HTTP_200_OK,
            )

        user.is_email_verified = True
        user.save(update_fields=['is_email_verified'])

        return Response(
            {'message': 'Email verification successful.'},
            status=status.HTTP_200_OK,
        )


class ResendVerificationView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = ResendVerificationSerializer(
            data=request.data
        )
        serializer.is_valid(raise_exception=True)

        email = serializer.validated_data['email']
        user = User.objects.filter(
            email__iexact=email
        ).first()

        if (
            user is not None
            and user.is_active
            and not user.is_email_verified
        ):
            try:
                send_verification_email(
                    user,
                    request=request,
                )
            except EmailDeliveryError:
                logger.warning(
                    'Resend verification delivery failed for '
                    'user id=%s.',
                    user.pk,
                )

        return Response(
            {
                'message': (
                    'If an eligible account exists for this email, '
                    'a verification message has been sent.'
                ),
            },
            status=status.HTTP_200_OK,
        )


class PasswordResetRequestView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = PasswordResetRequestSerializer(
            data=request.data
        )
        serializer.is_valid(raise_exception=True)

        email = serializer.validated_data['email']
        user = User.objects.filter(
            email__iexact=email
        ).first()

        if user is not None and user.is_active:
            try:
                send_password_reset_email(
                    user,
                    request=request,
                )
            except EmailDeliveryError:
                logger.warning(
                    'Password-reset email delivery failed for '
                    'user id=%s.',
                    user.pk,
                )

        return Response(
            {
                'message': (
                    'If an account exists for this email, '
                    'password-reset instructions have been sent.'
                ),
            },
            status=status.HTTP_200_OK,
        )


class PasswordResetConfirmView(APIView):
    permission_classes = [AllowAny]

    def post(self, request):
        serializer = PasswordResetConfirmSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        user = serializer.validated_data['user']
        new_password = serializer.validated_data['new_password']

        user.set_password(new_password)
        user.save(update_fields=['password'])

        # Revoke all existing refresh tokens for this user.
        for outstanding_token in OutstandingToken.objects.filter(user=user):
            BlacklistedToken.objects.get_or_create(
                token=outstanding_token
            )

        return Response(
            {
                'message': (
                    'Password reset successful. '
                    'Log in using the new password.'
                ),
            },
            status=status.HTTP_200_OK,
        )


class ProfileImageView(APIView):
    permission_classes = [IsAuthenticated]
    parser_classes = [MultiPartParser, FormParser]

    def patch(self, request):
        user = request.user

        old_image_name = None
        old_image_storage = None

        if user.profile_image:
            old_image_name = user.profile_image.name
            old_image_storage = user.profile_image.storage

        serializer = ProfileImageSerializer(
            user,
            data=request.data,
        )
        serializer.is_valid(raise_exception=True)

        updated_user = serializer.save()
        new_image_name = updated_user.profile_image.name

        if (
            old_image_name
            and old_image_name != new_image_name
            and old_image_storage is not None
            and old_image_storage.exists(old_image_name)
        ):
            old_image_storage.delete(old_image_name)

        return Response(
            {
                'message': 'Profile image updated successfully.',
                'user': UserSerializer(updated_user).data,
            },
            status=status.HTTP_200_OK,
        )

    def delete(self, request):
        user = request.user

        if not user.profile_image:
            return Response(
                {
                    'message': 'No profile image is currently set.',
                    'user': UserSerializer(user).data,
                },
                status=status.HTTP_200_OK,
            )

        image_name = user.profile_image.name
        image_storage = user.profile_image.storage

        user.profile_image = None
        user.save(update_fields=['profile_image'])

        if image_storage.exists(image_name):
            image_storage.delete(image_name)

        return Response(
            {
                'message': 'Profile image removed successfully.',
                'user': UserSerializer(user).data,
            },
            status=status.HTTP_200_OK,
        )