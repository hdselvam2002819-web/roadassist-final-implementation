from decimal import Decimal

from django.core.exceptions import ValidationError
from django.core.validators import MaxValueValidator, MinValueValidator
from django.db import models

from providers.models import ProviderCapability, ProviderProfile
from service_requests.models import ServiceRequest


class ProviderMatch(models.Model):
    service_request = models.ForeignKey(
        ServiceRequest,
        on_delete=models.CASCADE,
        related_name='provider_matches',
    )
    provider_profile = models.ForeignKey(
        ProviderProfile,
        on_delete=models.PROTECT,
        related_name='provider_matches',
    )
    matched_capability = models.ForeignKey(
        ProviderCapability,
        on_delete=models.PROTECT,
        related_name='provider_matches',
    )
    distance_km = models.DecimalField(
        max_digits=8,
        decimal_places=2,
        validators=[MinValueValidator(Decimal('0'))],
    )
    match_score = models.DecimalField(
        max_digits=5,
        decimal_places=2,
        validators=[
            MinValueValidator(Decimal('0')),
            MaxValueValidator(Decimal('100')),
        ],
    )
    rank = models.PositiveIntegerField(
        validators=[MinValueValidator(1)],
    )
    match_reason = models.TextField()
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        ordering = ['service_request', 'rank']
        constraints = [
            models.UniqueConstraint(
                fields=['service_request', 'provider_profile'],
                name='unique_provider_match_per_request',
            ),
            models.UniqueConstraint(
                fields=['service_request', 'rank'],
                name='unique_rank_per_request',
            ),
        ]

    def clean(self):
        super().clean()

        errors = {}

        if self.match_score is not None:
            if not Decimal('0') <= self.match_score <= Decimal('100'):
                errors['match_score'] = (
                    'The match score must be between 0 and 100.'
                )

        if self.distance_km is not None and self.distance_km < 0:
            errors['distance_km'] = 'Distance cannot be negative.'

        if self.rank is not None and self.rank < 1:
            errors['rank'] = 'Rank must be a positive number.'

        if (
            self.matched_capability_id
            and self.provider_profile_id
            and self.matched_capability.provider_profile_id
            != self.provider_profile_id
        ):
            errors['matched_capability'] = (
                'The matched capability must belong to the selected provider.'
            )

        if errors:
            raise ValidationError(errors)

    def __str__(self):
        return (
            f'Request #{self.service_request_id} - '
            f'Rank {self.rank} - {self.provider_profile.business_name}'
        )