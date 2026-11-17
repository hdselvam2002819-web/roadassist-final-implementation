from django.contrib.auth.models import AbstractUser
from django.db import models
from django.db.models.functions import Lower


class User(AbstractUser):
    class Role(models.TextChoices):
        DRIVER = "driver", "Driver"
        PROVIDER = "provider", "Garage / Mechanic / Service Provider"
        ADMIN = "admin", "Administrator"

    email = models.EmailField(unique=True)
    role = models.CharField(
        max_length=20,
        choices=Role.choices,
        default=Role.DRIVER,
    )
    phone_number = models.CharField(max_length=20)
    is_email_verified = models.BooleanField(default=False)

    profile_image = models.ImageField(
        upload_to="profile_images/",
        null=True,
        blank=True,
    )

    class Meta:
        verbose_name = "user"
        verbose_name_plural = "users"

        constraints = [
            models.UniqueConstraint(
                Lower("email"),
                name="accounts_user_email_ci_unique",
            ),
        ]

    def __str__(self):
        return f"{self.username} ({self.role})"


class PendingEmailChange(models.Model):
    """One pending email change per account; never stores a plaintext code."""

    user = models.OneToOneField(
        User,
        on_delete=models.CASCADE,
        related_name="pending_email_change",
    )
    new_email = models.EmailField(max_length=254)
    original_email = models.EmailField(max_length=254)
    password_stamp = models.CharField(max_length=64)
    code_digest = models.CharField(max_length=64)
    requested_at = models.DateTimeField()
    failed_attempts = models.PositiveSmallIntegerField(default=0)

    def __str__(self):
        return f"Pending email change for user {self.user_id}"
