
from statistics import mean, median
from time import perf_counter
from uuid import uuid4

from .tests_api import StructuredDiagnosticsAPITests


class DiagnosticResponseTimeBenchmark(StructuredDiagnosticsAPITests):

    def test_20_unique_submissions(self):
        # Enable the existing diagnostic test reference data.
        self._activate_references()

        # Warm-up submission (excluded from measurements).
        warmup = self._post(
            self._payload(submission_id=str(uuid4()))
        )
        self.assertEqual(warmup.status_code, 201, warmup.data)

        times = []

        for number in range(1, 21):
            # Every request must have a new submission ID.
            payload = self._payload(
                submission_id=str(uuid4())
            )

            start = perf_counter()
            response = self._post(payload)
            elapsed_ms = (perf_counter() - start) * 1000

            self.assertEqual(
                response.status_code, 201, response.data
            )
            self.assertFalse(response.data["replayed"])

            times.append(elapsed_ms)

            print(
                f"RT04 Request {number:02d}: "
                f"{elapsed_ms:.2f} ms"
            )

        print("\n===== RT04 RESULTS =====")
        print(f"Successful requests: {len(times)}/20")
        print(f"Average: {mean(times):.2f} ms")
        print(f"Median: {median(times):.2f} ms")
        print(f"Fastest: {min(times):.2f} ms")
        print(f"Slowest: {max(times):.2f} ms")
        print("========================\n")
