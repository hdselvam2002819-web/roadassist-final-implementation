# RoadAssist

**A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers**

RoadAssist is an Android application prototype for reporting vehicle breakdowns, receiving preliminary rule-based diagnostic and safety guidance, finding compatible garages, coordinating roadside assistance, and completing test-mode card payments. It provides separate interfaces for **Drivers** and **Garage Providers**, with administrative management through **Django Admin**.

The project is an academic prototype, not a deployed roadside assistance network or a production payment service.

## Application Features

### Driver

- **Account and profile:** Registration, email verification, login, secure logout, password recovery, profile photos, account editing, and verified changes to the login email.
- **Vehicles:** Register and manage vehicles; archive a vehicle without deleting its historical service requests.
- **Diagnostics:** Answer structured questions and receive preliminary troubleshooting and safety guidance using predefined rules. Drivers may also bypass the diagnostic questionnaire to request assistance directly.
- **Breakdown reporting:** Select a vehicle, identify a breakdown location using a map and location search, and submit a roadside assistance request.
- **Requests:** View New, Active, and Done requests, their status histories, garage contact information, and relevant service details.
- **Assigned mechanic:** View the assigned mechanic's name and telephone number. While the mechanic is **On the way**, open a garage-provided Google Maps live-location sharing link, when available.
- **Completion and payment:** Review the recorded work and service charge, confirm completion, and make an online **test card payment** using Stripe-hosted Checkout. Mechanic contact details remain available in the completed request details without the tracking link.

### Garage Provider

- **Garage setup:** Maintain business details, contact information, service location, supported vehicles and makes, fuel types, issue categories, fault areas, and assistance types.
- **Approval and availability:** Become eligible for matching only when the account and garage meet the applicable approval, capability, and availability requirements.
- **Offers and jobs:** Review compatible offers, accept or reject them, manage multiple active jobs, update progress, and review completed jobs.
- **Mechanic assignment:** After accepting a job, record the assigned mechanic's name, phone number, and external Google Maps live-location sharing link, with a confirmation of the mechanic's consent. Mechanic assignment is required before marking the job **On the way**.
- **Job completion:** Record a final service charge and work summary for driver review. Assigned-mechanic contact information remains available in completed-job details; the tracking link is not exposed after completion.

### Administrator

The secured Django Admin interface supports management of accounts, provider approvals, vehicles, diagnostic rules and reports, garage capabilities, requests and status histories, matching records, and payments.

## Rule-Based Diagnostics and Matching

RoadAssist uses predefined rules rather than AI-generated mechanical diagnoses. Its guidance is preliminary and does not replace professional inspection.

Matching evaluates configured garage capabilities and eligibility, including vehicle type, make, fuel type, issue or fault area, assistance type, garage availability and approval, and geographic distance. Garage offers and responses are recorded. Where the matching workflow permits, a driver can retry matching on the existing request without creating a duplicate request.

## Roadside Assistance Workflow

1. A Driver selects a vehicle and follows guided diagnostics or requests direct assistance.
2. The Driver confirms the breakdown location and submits the request.
3. The backend identifies eligible garages and generates offers.
4. A Garage Provider accepts an offer and assigns a mechanic with contact details and a consent-confirmed Google Maps sharing link.
5. When the garage marks the job **On the way**, the Driver can use **Track Mechanic** to open the external sharing link. The garage continues to update job progress, such as **Arrived** and **In progress**.
6. The garage marks the work as finished and records the service charge and work summary.
7. The Driver reviews the work and amount, then confirms completion.
8. The Driver completes Stripe Checkout in test mode; the backend verifies the payment event and updates the payment record.

### Workflow and Access Rules

- A Driver account can have **only one active roadside assistance request at a time**, regardless of the number of registered vehicles.
- A Garage Provider can manage several jobs concurrently. Garage approval alone does not automatically enable offer availability.
- Completing a diagnostic questionnaire does **not** automatically create an assistance request.
- A completed request with an outstanding payment requirement blocks a new request until that requirement is resolved.
- A return from the Stripe payment page does not itself establish payment success. Verified backend payment events determine the recorded payment status.
- Authenticated account roles, request ownership, accepted-garage assignment, and workflow status control access to sensitive request and mechanic details.

## Location and Status Updates

RoadAssist uses `flutter_map`, map tiles, location services, and place search for selecting breakdown and garage locations. **Mechanic live-location viewing is a separate, external Google Maps feature.** The garage supplies a sharing link, which the Driver can open while the mechanic is travelling.

RoadAssist **does not** continuously obtain, store, or stream the mechanic's live GPS coordinates. The external link may depend on the mechanic's Google Maps sharing settings, permissions, and sharing duration. Opening it can reveal information supplied by Google Maps, such as the sharing account's identity. The application cannot independently verify that a submitted link is still providing a live location.

Driver request views and Garage Home/Jobs views use foreground periodic refresh (approximately 15 seconds) for request and job statuses. This refresh is **not** a live GPS stream or push notification system. Tracking access is removed from completed requests; assigned-mechanic name and phone remain available in the relevant Done-tab details.

For implementation and privacy boundaries, see [Mechanic Assignment and Location Sharing](docs/mechanic_assignment_and_location_sharing.md).

## Technology Stack

| Component | Technology |
|---|---|
| Android client | Flutter and Dart |
| API and business logic | Python, Django, Django REST Framework |
| Database | PostgreSQL |
| Authentication | JWT / SimpleJWT, refresh-token blacklisting, secure mobile token storage |
| Maps and search | `flutter_map`, OpenStreetMap, device location and place search|
| External mechanic location sharing | Google Maps sharing links opened outside the RoadAssist map |
| Payments | Stripe Checkout and signed webhook verification (**test mode only**) |
| Administration | Django Admin |
| Testing | Django test framework, Flutter test framework, Postman |
| Development and source control | VS Code, Android Studio, Git and GitHub |

## Repository Structure

| Path | Description |
|---|---|
| `backend/` | Django project, REST APIs, models, migrations, business rules, and backend tests |
| `mobile/` | Flutter Android client, role-specific interfaces, services, and automated tests |
| `docs/` | Current technical documentation, evaluation notes, and historical milestone records |
| `README.md` | Repository overview and links to supporting documentation |

### Technical Documentation

- [Application Implementation Overview](docs/application_implementation_overview.md) — architecture, implemented workflows, boundaries and verification.
- [Mechanic Assignment and Location Sharing](docs/mechanic_assignment_and_location_sharing.md) — consent, status-dependent access, external links and limitations.
- [Objective 5 Technical Evaluation](docs/objective5_technical_evaluation.md) — measured backend response times and controlled matching evaluations.

Historical Phase 0, Phase 3A, Phase 5B.6 and Phase 5B.7 notes preserve the scope and evidence of their original milestones; earlier test counts in those files are not the final application test totals.

## Development and Verification

The application runs as a Flutter Android client communicating with a Django REST backend backed by PostgreSQL. Running it locally requires the project's dependencies, database configuration, and appropriate development environment settings. Features that use email delivery, location services, Google Maps sharing, or Stripe Checkout require those external services to be configured or available. **Never commit secrets, real credentials, or private sharing links to the repository.**

After configuring the local environment, the following commands run the automated checks:

```powershell
# From the repository's backend/ directory, with Python dependencies configured:
$env:ROADASSIST_DB_BACKEND = "postgresql"
python manage.py test

# From the repository's mobile/ directory, with Flutter configured:
flutter analyze
flutter test
```

### Latest Recorded Verification — 22 November 2026

| Check | Recorded result |
|---|---|
| Flutter automated test suite | **1,658 passed** |
| Flutter static analysis | **No issues found** |
| Django automated test suite (PostgreSQL) | **235 tests: 234 passed, 1 skipped** |
| Mechanic-sharing Django tests | **18 passed** |
| Android visual and workflow checks | Driver and Garage flows checked on physical Android device and emulator |

The single skipped backend test concerns SQLite-specific behaviour when the suite is run with PostgreSQL. These are local development and regression results, not production load or security certifications.

The [Objective 5 Technical Evaluation](docs/objective5_technical_evaluation.md) separately reports response-time measurements and **30/30 correct outcomes for predefined synthetic matching scenarios**. That result describes controlled eligibility decisions, **not** universal real-world matching accuracy.

**User acceptance testing (UAT):** User acceptance testing was conducted with 10 participants who evaluated the driver and garage provider functionalities. All participants completed their assigned tasks, with 70% completing them independently. The general usability evaluation achieved an overall mean rating of 4.66 out of 5, while overall satisfaction achieved a rating of 4.8 out of 5. No technical problems were reported by participants during the evaluation. These findings represent a preliminary usability evaluation within a controlled testing environment.

## Project Scope

RoadAssist demonstrates an integrated rule-based roadside-assistance workflow for academic evaluation. It does not offer production garage dispatch, independently verified live tracking, push notifications, real-money payment processing, or a guaranteed mechanical diagnosis. Online payments are restricted to **Stripe test mode**.

 ## Project Evaluation Summary

| Evaluation | Result |
|---|---|
| Flutter automated testing | 1,658 tests passed |
| Flutter static analysis | No issues found |
| Django automated testing | 234 passed, 1 skipped |
| Matching accuracy | 100% across 30 predefined scenarios |
| Response time evaluation | 100/100 successful executions |
| Average API response times | 93–143 ms |
| Average diagnostic processing time | 21.77 ms |
| Average provider matching time | 23.90 ms |
| UAT participants | 10 |
| UAT task completion | 100% |
| Overall usability rating | 4.66/5 |
| Overall user satisfaction | 4.8/5 |

These results were obtained under controlled testing conditions and do not represent production-level performance or guaranteed real-world accuracy.

## Project Information

- **Project:** A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
- **Application Name:** RoadAssist
- **Developer:** S. Hashini Dewmini
- **Degree:** BSc (Hons) Computer Science in Software Engineering
- **University:** Kingston University London
- **Academic Partner:** ESOFT Uni
- **Project Type:** Final Year Individual Project
- **Year:** 2026
