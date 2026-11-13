from uuid import UUID

from django.contrib.auth import get_user_model
from django.contrib.auth.models import Permission
from django.test import TestCase
from django.urls import reverse

from vehicles.models import Vehicle

from .models import FaultArea, IssueCategory, IssueReport


class DiagnosticAdminTests(TestCase):
    @classmethod
    def setUpTestData(cls):
        users = get_user_model().objects
        cls.superuser = users.create_superuser(
            username="diagnostics-superuser",
            email="diagnostics-superuser@example.test",
            phone_number="+447700900101",
            role="admin",
            password=None,
        )
        cls.driver = users.create_user(
            username="diagnostics-driver",
            email="diagnostics-driver@example.test",
            phone_number="+447700900102",
            role="driver",
        )
        cls.vehicle = Vehicle.objects.create(
            driver=cls.driver,
            registration_number="AB24 XYZ",
            make="Example",
            model="Hatchback",
            year=2024,
            vehicle_type="car",
            fuel_type="petrol",
        )
        cls.legacy_category = IssueCategory.objects.create(
            name="Legacy Admin test category",
        )
        cls.fault = (
            FaultArea.objects.filter(
                issue_category__code="brakes_steering",
                code__isnull=False,
            )
            .select_related("issue_category")
            .order_by("pk")[0]
        )
        cls.category = cls.fault.issue_category

        cls.structured = IssueReport.objects.create(
            driver=cls.driver,
            vehicle=cls.vehicle,
            issue_category=cls.category,
            possible_fault_area=cls.fault,
            description="Synthetic diagnostic report",
            severity_level="emergency",
            submission_id=UUID("00112233-4455-4677-8899-aabbccddeeff"),
            submission_fingerprint="f" * 64,
            diagnostic_snapshot={
                "snapshot_schema_version": 1,
                "description": "<script>diagnostic-admin-test</script>",
            },
        )
        cls.legacy = IssueReport.objects.create(
            driver=cls.driver,
            vehicle=cls.vehicle,
            issue_category=cls.legacy_category,
            description="Synthetic legacy report",
        )

    def setUp(self):
        self.client.force_login(self.superuser)

    def report_url(self, action, report=None):
        args = [report.pk] if report is not None else None
        return reverse(f"admin:diagnostics_issuereport_{action}", args=args)

    def saved_report(self, report):
        return IssueReport.objects.filter(pk=report.pk).values().get()

    def test_structured_report_is_inspectable_but_cannot_be_edited(self):
        url = self.report_url("change", self.structured)
        before = self.saved_report(self.structured)

        response = self.client.get(url)
        self.assertContains(response, "Diagnostic snapshot")
        self.assertContains(
            response, "&lt;script&gt;diagnostic-admin-test&lt;/script&gt;"
        )
        self.assertNotContains(response, "<script>diagnostic-admin-test</script>")
        self.assertNotContains(response, self.structured.submission_fingerprint)
        self.assertFalse(response.context["has_change_permission"])

        response = self.client.post(
            url,
            {
                "driver": self.superuser.pk,
                "issue_category": self.legacy_category.pk,
                "severity_level": "low",
                "diagnostic_snapshot": "{}",
                "_save": "Save",
            },
        )
        self.assertEqual(response.status_code, 403)
        self.assertEqual(self.saved_report(self.structured), before)

    def test_structured_report_cannot_be_deleted_individually(self):
        url = self.report_url("delete", self.structured)

        self.assertEqual(self.client.get(url).status_code, 403)
        self.assertEqual(self.client.post(url, {"post": "yes"}).status_code, 403)
        self.assertTrue(IssueReport.objects.filter(pk=self.structured.pk).exists())

    def test_bulk_delete_action_is_absent_and_forged_post_deletes_nothing(self):
        url = self.report_url("changelist")

        self.assertNotContains(self.client.get(url), 'value="delete_selected"')
        response = self.client.post(
            url,
            {
                "action": "delete_selected",
                "_selected_action": [self.structured.pk, self.legacy.pk],
                "select_across": "0",
                "index": "0",
                "post": "yes",
            },
        )
        self.assertIn(response.status_code, (200, 302))
        self.assertEqual(
            IssueReport.objects.filter(
                pk__in=[self.structured.pk, self.legacy.pk],
            ).count(),
            2,
        )

    def test_empty_snapshot_alone_is_enough_to_protect_a_report(self):
        IssueReport.objects.filter(pk=self.legacy.pk).update(diagnostic_snapshot={})

        self.assertEqual(
            self.client.post(self.report_url("change", self.legacy)).status_code,
            403,
        )
        self.assertEqual(
            self.client.post(
                self.report_url("delete", self.legacy),
                {"post": "yes"},
            ).status_code,
            403,
        )
        self.assertEqual(self.saved_report(self.legacy)["diagnostic_snapshot"], {})

    def test_unreferenced_legacy_report_keeps_individual_admin_permissions(self):
        response = self.client.get(self.report_url("change", self.legacy))
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.context["has_change_permission"])

        response = self.client.post(
            self.report_url("delete", self.legacy),
            {"post": "yes"},
        )
        self.assertEqual(response.status_code, 302)
        self.assertFalse(IssueReport.objects.filter(pk=self.legacy.pk).exists())

    def test_admin_access_requires_staff_status_and_model_permission(self):
        user = get_user_model().objects.create_user(
            username="diagnostics-viewer",
            email="diagnostics-viewer@example.test",
            phone_number="+447700900103",
            role="admin",
            is_staff=True,
        )
        url = self.report_url("change", self.legacy)
        self.client.force_login(user)
        self.assertEqual(self.client.get(url).status_code, 403)

        permission = Permission.objects.get(
            content_type__app_label="diagnostics",
            codename="view_issuereport",
        )
        user.user_permissions.add(permission)
        self.assertEqual(self.client.get(url).status_code, 200)
        self.assertEqual(self.client.post(url, {"_save": "Save"}).status_code, 403)
        self.assertEqual(
            self.client.post(
                self.report_url("delete", self.legacy),
                {"post": "yes"},
            ).status_code,
            403,
        )

        user.is_staff = False
        user.save(update_fields=["is_staff"])
        response = self.client.get(url)
        self.assertEqual(response.status_code, 302)
        self.assertTrue(response.url.startswith(reverse("admin:login")))

    def test_reference_activation_does_not_reassign_codes_or_rewrite_report(self):
        before = self.saved_report(self.structured)
        IssueCategory.objects.filter(pk=self.category.pk).update(is_active=False)
        FaultArea.objects.filter(pk=self.fault.pk).update(is_active=False)

        response = self.client.post(
            reverse("admin:diagnostics_issuecategory_change", args=[self.category.pk]),
            {
                "name": self.category.name,
                "description": self.category.description,
                "code": "unreviewed_category",
                "is_active": "on",
                "_save": "Save",
            },
        )
        self.assertEqual(response.status_code, 302)

        response = self.client.post(
            reverse("admin:diagnostics_faultarea_change", args=[self.fault.pk]),
            {
                "name": self.fault.name,
                "description": self.fault.description,
                "issue_category": self.legacy_category.pk,
                "code": "unreviewed_fault",
                "is_active": "on",
                "_save": "Save",
            },
        )
        self.assertEqual(response.status_code, 302)

        category = IssueCategory.objects.get(pk=self.category.pk)
        fault = FaultArea.objects.get(pk=self.fault.pk)
        self.assertTrue(category.is_active)
        self.assertTrue(fault.is_active)
        self.assertEqual(category.code, self.category.code)
        self.assertEqual(fault.code, self.fault.code)
        self.assertEqual(fault.issue_category_id, self.category.pk)
        self.assertEqual(self.saved_report(self.structured), before)
