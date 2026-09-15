from django.contrib.auth import get_user_model
from django.contrib.auth.password_validation import validate_password
from django.core.exceptions import ValidationError as DjangoValidationError
from rest_framework import serializers
from rest_framework.exceptions import AuthenticationFailed


User = get_user_model()


class UserSerializer(serializers.ModelSerializer):
    class Meta:
        model = User
        fields = (
            'id',
            'username',
            'email',
            'role',
            'phone_number',
            'is_email_verified',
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

        user = User.objects.create_user(
            password=password,
            is_email_verified=False,
            is_staff=False,
            is_superuser=False,
            **validated_data,
        )

        return user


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

        # Phase 4A development-only decision:
        # Email verification is not enforced until Phase 4A.2.
        attrs['user'] = user
        return attrs


class LogoutSerializer(serializers.Serializer):
    refresh = serializers.CharField(
        write_only=True,
        trim_whitespace=False,
    )