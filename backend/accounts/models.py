from django.contrib.auth.models import AbstractUser
from django.db import models


class User(AbstractUser):
    class Role(models.TextChoices):
        DRIVER = 'driver', 'Driver'
        PROVIDER = 'provider', 'Garage / Mechanic / Service Provider'
        ADMIN = 'admin', 'Administrator'

    email = models.EmailField(unique=True)
    role = models.CharField(
        max_length=20,
        choices=Role.choices,
        default=Role.DRIVER,
    )
    phone_number = models.CharField(max_length=20)
    is_email_verified = models.BooleanField(default=False)

    profile_image = models.ImageField(
        upload_to='profile_images/',
        null=True,
        blank=True,
    )

    def __str__(self):
        return f'{self.username} ({self.role})'