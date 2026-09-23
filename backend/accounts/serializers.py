from django.contrib.auth import get_user_model
from django.contrib.auth.password_validation import validate_password
from django.contrib.auth.tokens import default_token_generator
from django.core.exceptions import ValidationError as DjangoValidationError
from django.utils.encoding import force_str
from django.utils.http import urlsafe_base64_decode
from rest_framework import serializers
from rest_framework.exceptions import AuthenticationFailed
from PIL import Image, UnidentifiedImageError
from .tokens import email_verification_token_generator


User = get_user_model()


def get_user_from_uid(uid):
    try:
        user_id = force_str(urlsafe_base64_decode(uid))
        return User.objects.get(pk=user_id)
    except (
        TypeError,
        ValueError,
        OverflowError,
        UnicodeDecodeError,
        DjangoValidationError,
        User.DoesNotExist,
    ):
        return None


class UserSerializer(serializers.ModelSerializer):
    profile_image = serializers.ImageField(
        read_only=True,
        use_url=True,
    )

    class Meta:
        model = User
        fields = (
            'id',
            'username',
            'email',
            'role',
            'phone_number',
            'is_email_verified',
            'profile_image',
        )
        read_only_fields = fields


class RegisterSerializer(serializers.ModelSerializer):
    role = serializers.ChoiceField(
        choices=(
            (User.Role.DRIVER, 'Driver'),
            (User.Role.PROVIDER, 'Provider'),
        )
    )
    password = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )
    password_confirm = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )

    class Meta:
        model = User
        fields = (
            'username',
            'email',
            'phone_number',
            'role',
            'password',
            'password_confirm',
        )

    def validate_username(self, value):
        value = value.strip()

        if User.objects.filter(username__iexact=value).exists():
            raise serializers.ValidationError(
                'A user with this username already exists.'
            )

        return value

    def validate_email(self, value):
        value = value.strip().lower()

        if User.objects.filter(email__iexact=value).exists():
            raise serializers.ValidationError(
                'A user with this email address already exists.'
            )

        return value

    def validate_phone_number(self, value):
        value = value.strip()

        if not value:
            raise serializers.ValidationError(
                'Phone number is required.'
            )

        return value

    def validate(self, attrs):
        password = attrs.get('password')
        password_confirm = attrs.get('password_confirm')

        if password != password_confirm:
            raise serializers.ValidationError({
                'password_confirm': 'The two passwords do not match.',
            })

        temporary_user = User(
            username=attrs.get('username'),
            email=attrs.get('email'),
            phone_number=attrs.get('phone_number'),
            role=attrs.get('role'),
        )

        try:
            validate_password(password, user=temporary_user)
        except DjangoValidationError as error:
            raise serializers.ValidationError({
                'password': list(error.messages),
            })

        return attrs

    def create(self, validated_data):
        validated_data.pop('password_confirm')
        password = validated_data.pop('password')

        return User.objects.create_user(
            password=password,
            is_email_verified=False,
            is_staff=False,
            is_superuser=False,
            **validated_data,
        )
    

class LoginSerializer(serializers.Serializer):
    email = serializers.EmailField()
    password = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )

    def validate(self, attrs):
        email = attrs.get('email', '').strip().lower()
        password = attrs.get('password')

        user = User.objects.filter(email__iexact=email).first()

        if (
            user is None
            or not user.check_password(password)
            or not user.is_active
        ):
            raise AuthenticationFailed(
                'Invalid email or password.'
            )

        if not user.is_email_verified:
            raise AuthenticationFailed(
                'Email verification is required before login.'
            )

        attrs['user'] = user
        return attrs


class LogoutSerializer(serializers.Serializer):
    refresh = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )


class VerifyEmailSerializer(serializers.Serializer):
    uid = serializers.CharField()
    token = serializers.CharField()

    def validate(self, attrs):
        user = get_user_from_uid(attrs.get('uid'))

        if user is None or not user.is_active:
            raise serializers.ValidationError({
                'detail': 'Invalid or expired verification information.',
            })

        if user.is_email_verified:
            attrs['user'] = user
            attrs['already_verified'] = True
            return attrs

        if not email_verification_token_generator.check_token(
            user,
            attrs.get('token'),
        ):
            raise serializers.ValidationError({
                'detail': 'Invalid or expired verification information.',
            })

        attrs['user'] = user
        attrs['already_verified'] = False
        return attrs


class ResendVerificationSerializer(serializers.Serializer):
    email = serializers.EmailField()

    def validate_email(self, value):
        return value.strip().lower()


class PasswordResetRequestSerializer(serializers.Serializer):
    email = serializers.EmailField()

    def validate_email(self, value):
        return value.strip().lower()


class PasswordResetConfirmSerializer(serializers.Serializer):
    uid = serializers.CharField()
    token = serializers.CharField()
    new_password = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )
    new_password_confirm = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )

    def validate(self, attrs):
        user = get_user_from_uid(attrs.get('uid'))

        if (
            user is None
            or not user.is_active
            or not default_token_generator.check_token(
                user,
                attrs.get('token'),
            )
        ):
            raise serializers.ValidationError({
                'detail': 'Invalid or expired password-reset information.',
            })

        new_password = attrs.get('new_password')
        new_password_confirm = attrs.get('new_password_confirm')

        if new_password != new_password_confirm:
            raise serializers.ValidationError({
                'new_password_confirm': (
                    'The two passwords do not match.'
                ),
            })

        try:
            validate_password(new_password, user=user)
        except DjangoValidationError as error:
            raise serializers.ValidationError({
                'new_password': list(error.messages),
            })

        attrs['user'] = user
        return attrs


class ProfileImageSerializer(serializers.ModelSerializer):
    MAX_FILE_SIZE = 5 * 1024 * 1024
    ALLOWED_FORMATS = {'JPEG', 'PNG', 'WEBP'}

    profile_image = serializers.ImageField(
        required=True,
        allow_empty_file=False,
        use_url=True,
    )

    class Meta:
        model = User
        fields = ('profile_image',)

    def validate_profile_image(self, value):
        if value.size > self.MAX_FILE_SIZE:
            raise serializers.ValidationError(
                'Profile image must not exceed 5 MB.'
            )

        try:
            value.seek(0)

            with Image.open(value) as image:
                image_format = image.format
                image.verify()

        except (UnidentifiedImageError, OSError, ValueError):
            raise serializers.ValidationError(
                'Upload a valid JPG, PNG, or WEBP image.'
            )
        finally:
            value.seek(0)

        if image_format not in self.ALLOWED_FORMATS:
            raise serializers.ValidationError(
                'Only JPG, PNG, and WEBP images are allowed.'
            )

        return value