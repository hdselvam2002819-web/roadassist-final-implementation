from django.contrib import admin
from django.contrib.auth.models import Group, Permission
from django.test import TestCase
from django.urls import reverse
from rest_framework_simplejwt.token_blacklist.models import BlacklistedToken, OutstandingToken

from accounts.models import PendingEmailChange, User
from service_requests.tests import make_user


class AccountAdminPermissionsTests(TestCase):
    @classmethod
    def setUpTestData(cls):
        cls.target = make_user()
        cls.staff = make_user("admin")
        cls.root = make_user("admin")
        cls.staff.is_staff = True
        cls.staff.save(update_fields=["is_staff"])
        cls.root.is_staff = True
        cls.root.is_superuser = True
        cls.root.save(update_fields=["is_staff", "is_superuser"])
        cls.group = Group.objects.create(name="Admin test group")

    def grant(self, app, *codenames):
        self.staff.user_permissions.add(*Permission.objects.filter(
            content_type__app_label=app, codename__in=codenames
        ))

    def test_user_view_requires_explicit_permission_and_mutations_are_denied(self):
        self.grant("accounts", "add_user", "change_user", "delete_user")
        self.client.force_login(self.staff)
        url = reverse("admin:accounts_user_change", args=[self.target.pk])
        self.assertEqual(self.client.get(url).status_code, 403)

        self.grant("accounts", "view_user")
        self.client.force_login(self.staff)
        page = self.client.get(url)
        self.assertNotContains(page, "field-password", status_code=200)
        before = User.objects.values().get(pk=self.target.pk)
        count = User.objects.count()
        attempts = (
            (url, {"role": "admin", "is_staff": "on", "is_superuser": "on", "_save": "Save"}),
            (reverse("admin:accounts_user_add"), {"_save": "Save"}),
            (reverse("admin:accounts_user_delete", args=[self.target.pk]), {"post": "yes"}),
            (reverse("admin:auth_user_password_change", args=[self.target.pk]), {}),
        )
        for path, data in attempts:
            with self.subTest(path=path):
                self.assertEqual(self.client.post(path, data).status_code, 403)
        self.assertEqual(User.objects.values().get(pk=self.target.pk), before)
        self.assertEqual(User.objects.count(), count)

    def test_group_permission_changes_are_superuser_only(self):
        self.grant("auth", "view_group", "change_group")
        permission = Permission.objects.get(
            content_type__app_label="accounts", codename="change_user"
        )
        url = reverse("admin:auth_group_change", args=[self.group.pk])
        data = {"name": self.group.name, "permissions": [permission.pk], "_save": "Save"}
        self.client.force_login(self.staff)
        self.assertEqual(self.client.get(url).status_code, 200)
        self.assertEqual(self.client.post(url, data).status_code, 403)
        self.assertFalse(self.group.permissions.exists())
        self.client.force_login(self.root)
        self.assertEqual(self.client.post(url, data).status_code, 302)
        self.assertTrue(self.group.permissions.filter(pk=permission.pk).exists())

    def test_superuser_retains_user_change_form(self):
        self.client.force_login(self.root)
        page = self.client.get(reverse("admin:accounts_user_change", args=[self.target.pk]))
        self.assertEqual(page.status_code, 200)
        self.assertTrue({"role", "is_staff", "user_permissions"} <= set(
            page.context["adminform"].form.fields
        ))

    def test_authentication_state_has_no_admin_registration(self):
        for model in (PendingEmailChange, OutstandingToken, BlacklistedToken):
            with self.subTest(model=model):
                self.assertFalse(admin.site.is_registered(model))
