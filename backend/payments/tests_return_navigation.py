from urllib.parse import parse_qs, urlparse

from django.test import SimpleTestCase

from .services import _roadassist_return_url


class StripeReturnNavigationTests(SimpleTestCase):
    def test_attaches_correct_request_without_claiming_payment(self):
        url = _roadassist_return_url("https://example.org/", 12)
        parsed = urlparse(url)
        self.assertEqual(parsed.scheme, "https")
        self.assertEqual(parse_qs(parsed.query), {"request_id": ["12"]})

    def test_preserves_other_query_and_replaces_old_reference(self):
        url = _roadassist_return_url(
            "https://example.org/return/?x=hello&request_id=4", 12
        )
        self.assertEqual(
            parse_qs(urlparse(url).query),
            {"x": ["hello"], "request_id": ["12"]},
        )
