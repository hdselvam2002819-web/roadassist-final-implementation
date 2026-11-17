from django.urls import path
from rest_framework_simplejwt.views import TokenRefreshView

from .account_editing import (
    AccountDetailsView,
    EmailChangeConfirmView,
    EmailChangeRequestView,
)
from .views import (
    CurrentUserView,
    LoginView,
    LogoutView,
    PasswordResetConfirmView,
    PasswordResetRequestView,
    ProfileImageView,
    RegisterView,
    ResendVerificationView,
    VerifyEmailView,
)

app_name = "accounts"


urlpatterns = [
    path("register/", RegisterView.as_view(), name="register"),
    path("login/", LoginView.as_view(), name="login"),
    path("me/", CurrentUserView.as_view(), name="current-user"),
    path("account-details/", AccountDetailsView.as_view(), name="account-details"),
    path(
        "email-change/request/",
        EmailChangeRequestView.as_view(),
        name="email-change-request",
    ),
    path(
        "email-change/confirm/",
        EmailChangeConfirmView.as_view(),
        name="email-change-confirm",
    ),
    path(
        "profile-image/",
        ProfileImageView.as_view(),
        name="profile-image",
    ),
    path(
        "token/refresh/",
        TokenRefreshView.as_view(),
        name="token-refresh",
    ),
    path("logout/", LogoutView.as_view(), name="logout"),
    path(
        "verify-email/",
        VerifyEmailView.as_view(),
        name="verify-email",
    ),
    path(
        "resend-verification/",
        ResendVerificationView.as_view(),
        name="resend-verification",
    ),
    path(
        "password-reset/request/",
        PasswordResetRequestView.as_view(),
        name="password-reset-request",
    ),
    path(
        "password-reset/confirm/",
        PasswordResetConfirmView.as_view(),
        name="password-reset-confirm",
    ),
]
