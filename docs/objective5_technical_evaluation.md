# RoadAssist — Objective 5: Technical Evaluation

**Project:** A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Evaluation Date:** 21 November 2026
**Evaluation Areas:** Response Time and Garage Matching Accuracy
**Evaluation Environment:** Local Django Backend with PostgreSQL

---

## 1. Overview

This document presents the technical evaluation of RoadAssist, a mobile-based roadside assistance prototype developed using Flutter, Django, Django REST Framework, and PostgreSQL.

The evaluation addresses two performance measures identified in the project's fifth objective:

1. **Response Time:** Assessing the responsiveness of selected backend operations, including diagnostic processing and garage matching.
2. **Matching Accuracy:** Assessing whether the rule-based matching system correctly identifies eligible garages and excludes unsuitable providers under predefined test conditions.

The third evaluation measure, **User Satisfaction**, is assessed separately through user acceptance testing, task-completion observations, and participant feedback questionnaires.

All results in this document were obtained through controlled testing of the RoadAssist prototype.

---

## 2. Response-Time Evaluation

### 2.1 Objective

The purpose of response-time testing was to measure the execution time of selected backend operations and assess the responsiveness of the implemented system.

Five operations were evaluated:

- Driver assistance eligibility verification
- Driver service-request history retrieval
- Driver vehicle information retrieval
- Structured diagnostic processing
- Rule-based garage matching

### 2.2 Test Environment

| Component | Configuration |
|---|---|
| Backend Framework | Django and Django REST Framework |
| Database | PostgreSQL |
| API Testing Tool | Postman |
| Automated Testing Framework | Django Test Framework |
| API Response-Time Tests | RT01–RT03 |
| Diagnostic Processing Benchmark | RT04 |
| Garage Matching Benchmark | RT05 |
| Measurements per Operation | 20 |
| Postman Request Delay | 500 milliseconds |
| Testing Environment | Local development environment |

Two testing approaches were employed.

**HTTP API Testing (RT01–RT03)**

Postman Collection Runner was used to execute 20 authenticated HTTP GET requests for each endpoint. Response times were recorded from the Postman execution results.

**Backend Benchmarking (RT04–RT05)**

Dedicated Django benchmarking tests were used to measure diagnostic processing and matching-service execution. These benchmarks operated against an isolated PostgreSQL test database to avoid modifying the application's normal development data.

The benchmarking approach allowed repeated testing of operations that create database records or service-provider matches.

### 2.3 Response-Time Results

| Test ID | Operation | Average Response Time | Successful Executions |
|---|---|---:|---:|
| RT01 | Driver Assistance Eligibility | 122.00 ms | 20/20 |
| RT02 | Driver Service-Request History | 143.00 ms | 20/20 |
| RT03 | Driver Vehicle List | 93.00 ms | 20/20 |
| RT04 | Structured Diagnostic Processing | 21.77 ms | 20/20 |
| RT05 | Garage Matching Generation | 23.90 ms | 20/20 |

All five evaluations completed without recorded test failures.

### 2.4 Test Descriptions

#### RT01 — Driver Assistance Eligibility

**Endpoint:** `GET /api/service-requests/eligibility/`

This test measured the time required for the backend to determine whether an authenticated driver was eligible to create a new roadside assistance request.

The evaluation consisted of 20 HTTP requests using Postman Collection Runner.

**Result:** Average response time of **122.00 ms**, with 20 successful executions.

#### RT02 — Driver Service-Request History

**Endpoint:** `GET /api/service-requests/`

This test measured the time required to retrieve the authenticated driver's service-request information.

The evaluation consisted of 20 HTTP requests.

**Result:** Average response time of **143.00 ms**, with 20 successful executions.

#### RT03 — Driver Vehicle List

**Endpoint:** `GET /api/vehicles/`

This test measured the time required for the backend to retrieve vehicle information associated with an authenticated driver.

The evaluation consisted of 20 HTTP requests.

**Result:** Average response time of **93.00 ms**, with 20 successful executions.

#### RT04 — Structured Diagnostic Processing

**Endpoint:** `POST /api/diagnostics/v1/troubleshoot/`

**Benchmark File:** `backend/diagnostics/benchmark_rt04.py`

This benchmark evaluated the backend processing time for structured diagnostic submissions.

The benchmark:

1. Reused existing diagnostic test fixtures.
2. Executed one warm-up submission, excluded from measurements.
3. Generated unique submission identifiers for 20 additional requests.
4. Processed each request using the structured diagnostic API through Django's in-process test client.
5. Verified successful creation and persistence of each diagnostic report.
6. Recorded the execution time of each submission.

Unique identifiers ensured that the measurements represented new diagnostic submissions rather than retrieval of previously saved submissions.

**Results:**

| Metric | Value |
|---|---:|
| Successful Submissions | 20/20 |
| Average Processing Time | 21.77 ms |
| Median Processing Time | 18.31 ms |
| Minimum Processing Time | 15.92 ms |
| Maximum Processing Time | 54.38 ms |

The benchmark used a predefined starting/battery diagnostic scenario.

#### RT05 — Garage Matching Generation

**Core Function:** `generate_provider_matches()`

**Benchmark File:** `backend/matching/benchmark_rt05.py`

This benchmark measured the execution time of RoadAssist's rule-based garage matching service.

The evaluation used a controlled matching scenario containing 16 garage candidates:

- One garage satisfying the specified matching requirements.
- Fifteen garages containing conditions that made them unsuitable for the request.

The benchmark:

1. Created the predefined matching environment.
2. Performed one warm-up matching operation.
3. Executed the matching service 20 times.
4. Verified that the expected garage was selected.
5. Rolled back generated matches between measurements.
6. Recorded the execution time of each matching operation.

**Results:**

| Metric | Value |
|---|---:|
| Successful Matching Runs | 20/20 |
| Average Execution Time | 23.90 ms |
| Median Execution Time | 21.69 ms |
| Minimum Execution Time | 16.68 ms |
| Maximum Execution Time | 36.14 ms |

### 2.5 Interpretation

The results demonstrate that the evaluated backend operations completed successfully under the specified local testing conditions.

The three Postman-based API tests recorded average HTTP response times between **93 ms and 143 ms**.

The diagnostic-processing benchmark recorded an average execution time of **21.77 ms**, while the garage-matching benchmark recorded an average execution time of **23.90 ms**.

These results indicate satisfactory responsiveness within the evaluated prototype scenarios.

However, the measurements represent different execution scopes:

- RT01–RT03 measured local HTTP requests using Postman.
- RT04 measured diagnostic API processing through Django's in-process test client.
- RT05 measured the matching service function directly.

Consequently, the recorded averages should not be interpreted as directly comparable measurements of equivalent operations.

The evaluation does not establish production deployment performance, mobile end-to-end latency, performance under concurrent users, or large-scale scalability.

---

## 3. Garage Matching Accuracy Evaluation

### 3.1 Objective

The matching accuracy evaluation assessed whether RoadAssist's rule-based matching algorithm selected garages that satisfied predefined eligibility requirements while excluding garages that did not meet those requirements.

The evaluation focused on the correctness of the matching decisions under controlled conditions.

### 3.2 Evaluation Methodology

**Evaluation File:** `backend/matching/evaluation_ma01.py`

A total of **30 predefined synthetic scenarios** were executed using Django's automated testing framework and an isolated PostgreSQL test database.

Fifteen disqualifying conditions were examined in two configurations each:

1. **Unsuitable Garage Only:** The matching system was expected to reject the unsuitable garage and return no matches.
2. **Unsuitable Garage With Suitable Alternative:** The matching system was expected to exclude the unsuitable garage while selecting the suitable garage.

The expected results were defined according to the eligibility requirements implemented in the matching system.

For each scenario, the evaluation compared the expected matched garage capabilities against the actual results returned by the matching service.

### 3.3 Evaluated Matching Conditions

| No. | Matching Condition | Expected Behaviour for Unsuitable Garage |
|---|---|---|
| 1 | Unsupported Fuel Type | Excluded |
| 2 | No Declared Fuel Capability | Excluded |
| 3 | Unsupported Assistance Type | Excluded |
| 4 | No Declared Assistance Type | Excluded |
| 5 | Incorrect Vehicle Type | Excluded |
| 6 | Unsupported Issue Category | Excluded |
| 7 | Unsupported Fault Area | Excluded |
| 8 | Inactive Garage | Excluded |
| 9 | Unverified Garage | Excluded |
| 10 | Unavailable Garage | Excluded |
| 11 | Garage Outside Matching Radius | Excluded |
| 12 | Missing Garage Coordinates | Excluded |
| 13 | Inactive Provider Capability | Excluded |
| 14 | Inactive Provider Account | Excluded |
| 15 | Incorrect Provider Account Role | Excluded |

Each condition was evaluated both independently and alongside a suitable garage, producing 30 scenarios.

### 3.4 Matching Accuracy Results

| Evaluation Metric | Result |
|---|---:|
| Total Scenarios | 30 |
| Correct Scenarios | 30 |
| Incorrect Scenarios | 0 |
| Scenario Correctness | 100.00% |
| False Inclusions | 0 |
| Missed Suitable Garages | 0 |
| Overall Test Status | PASS |

**Scenario Correctness Calculation**

\[
\text{Scenario Correctness} =
\frac{\text{Correct Scenarios}}{\text{Total Scenarios}}
\times 100
\]

\[
= \frac{30}{30} \times 100 = 100\%
\]

All 30 scenarios produced the predefined expected matching results.

No unsuitable garages were included in the evaluated scenarios, and no expected suitable garages were omitted.

### 3.5 Additional Matching Verification

In addition to the dedicated accuracy evaluation, the existing matching test suite was executed.

**Test Module:** `matching.tests`

**Result:** 11 tests passed, with no reported failures.

These tests covered additional matching and workflow behaviour, including:

- Declared garage capability filtering
- Vehicle fuel and assistance-type compatibility
- Emergency-related matching requirements
- Fault-area eligibility
- Matching-radius boundaries
- Offer acceptance and eligibility revalidation
- Provider authorization
- Combined diagnostic concerns
- Historical matching behaviour

The existing functional tests provide complementary verification beyond the 30-scenario evaluation.

### 3.6 Interpretation

The evaluation demonstrated **100% scenario-level correctness across the 30 predefined synthetic matching scenarios**.

This result supports the conclusion that RoadAssist's matching algorithm correctly applied the evaluated eligibility rules under controlled testing conditions.

The result should not be interpreted as a guarantee of 100% real-world garage suitability or universal matching accuracy.

The evaluation used controlled test data, a limited set of conditions, and predefined expectations. It did not independently verify real garage capabilities, actual mechanic competence, or every possible combination of matching requirements.

The 30-scenario test primarily evaluated eligibility filtering rather than comprehensively measuring distance-ranking quality or real-world service outcomes.

---

## 4. Reproducing the Evaluations

### 4.1 Prerequisites

To reproduce the automated evaluations, the following are required:

- A configured RoadAssist Django backend
- Python virtual environment with the project's dependencies installed
- PostgreSQL configured for the backend
- A database account permitted to create and destroy Django test databases

The automated tests use Django's test database functionality. Test data is isolated from the normal development database.

### 4.2 Backend Setup

From the repository root, navigate to the backend directory:

```powershell
cd backend
```

Activate the Python virtual environment on Windows, using the location configured for the local installation:

```powershell
.\venv\Scripts\Activate.ps1
```

Select PostgreSQL as the database backend:

```powershell
$env:ROADASSIST_DB_BACKEND = "postgresql"
```

### 4.3 Diagnostic Response-Time Benchmark

```powershell
python manage.py test diagnostics.benchmark_rt04.DiagnosticResponseTimeBenchmark.test_20_unique_submissions --verbosity 2
```

### 4.4 Garage Matching Response-Time Benchmark

```powershell
python manage.py test matching.benchmark_rt05.MatchingResponseTimeBenchmark.test_20_matching_runs --verbosity 2
```

### 4.5 Matching Accuracy Evaluation

```powershell
python manage.py test matching.evaluation_ma01.MatchingAccuracyEvaluation.test_30_matching_scenarios --verbosity 2
```

### 4.6 Existing Matching Tests

```powershell
python manage.py test matching.tests --verbosity 2
```

### 4.7 Postman Response-Time Tests

The first three response-time tests can be reproduced using Postman with authenticated Driver requests.

**Endpoints:**

```http
GET /api/service-requests/eligibility/
GET /api/service-requests/
GET /api/vehicles/
```

**Collection Runner Configuration:**

| Setting | Value |
|---|---|
| Run Type | Functional |
| Run Method | Local |
| Iterations | 20 |
| Delay Between Requests | 500 ms |
| Authentication | Valid Driver JWT Access Token |

The API server must be running and accessible to Postman.

Response times may vary depending on the local environment, database contents, system load, and hardware specifications.

### 4.8 Test Discovery Note

The dedicated benchmarking and evaluation files are executed using explicit module paths.

Their filenames do not follow Django's default `test*.py` discovery naming convention. Consequently, they are not automatically included when running the project's standard test suite without explicit module selection.

---

## 5. Evaluation Limitations

The following limitations should be considered when interpreting the results:

1. **Local Testing Environment:** Tests were performed locally rather than against a production deployment.

2. **Limited Performance Samples:** Each response-time operation was measured 20 times. Larger samples would be required for more comprehensive performance analysis.

3. **Different Measurement Methods:** Postman HTTP response times, in-process API timings, and direct service-function timings represent different execution scopes.

4. **No Concurrent Load Testing:** The evaluation did not measure performance under simultaneous requests from multiple drivers and garages.

5. **Synthetic Matching Data:** Matching accuracy was evaluated against controlled test scenarios rather than verified real-world garage datasets.

6. **Limited Scenario Coverage:** The dedicated 30-scenario evaluation focused on eligibility filtering and does not represent every possible matching condition.

7. **No Real-World Arrival-Time Measurement:** The evaluation did not measure how long a garage or mechanic takes to reach a stranded driver.

8. **Separate Usability Evaluation:** User satisfaction and task-completion effectiveness require participant-based evaluation.

These limitations define the scope of the results and identify opportunities for future evaluation.

---

## 6. Conclusion

The technical evaluation of RoadAssist produced successful results across the five selected response-time operations and the controlled garage-matching scenarios.

All response-time tests completed 20 successful measurements, while the matching evaluation achieved **30 correct outcomes from 30 predefined scenarios**, corresponding to **100% scenario-level correctness**.

The existing matching test suite also passed all 11 tests, providing additional evidence that the implemented matching rules behave as expected under the tested conditions.

Overall, these results support the technical performance and rule-conformance of the RoadAssist prototype within its evaluated scope.

Further evaluation through participant usability testing, task-completion observations, and user satisfaction questionnaires is required to complete the broader usability assessment specified in Objective 5.

---

## 7. Related Evaluation Files

| File | Description |
|---|---|
| `backend/diagnostics/benchmark_rt04.py` | Structured diagnostic response-time benchmark |
| `backend/matching/benchmark_rt05.py` | Garage matching execution-time benchmark |
| `backend/matching/evaluation_ma01.py` | Thirty-scenario matching accuracy evaluation |
| `backend/matching/tests.py` | Existing automated matching tests |

The evaluation scripts and recorded results provide reproducible technical evidence for the RoadAssist final-year project.