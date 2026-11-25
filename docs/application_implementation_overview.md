# RoadAssist — Application Implementation Overview

**Project:** A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Implementation:** Flutter Android application, Django REST API, PostgreSQL, secured Django Admin, external Google Maps location sharing, and Stripe Checkout in test mode
**Documentation snapshot:** 25 November 2026

## Overview

RoadAssist is an integrated academic roadside-assistance prototype with separate Driver and Garage Provider interfaces. It supports vehicle and issue reporting, rule-based preliminary diagnostic guidance, garage matching, assignment of a mechanic, external location sharing during travel, request status management, driver confirmation, and test-mode online payment.

Business rules, permissions, and state transitions are enforced by the Django backend rather than relying solely on Flutter interface conditions.

## Architecture

| Layer or service | Implementation | Responsibility |
|---|---|---|
| Mobile application | Flutter, Dart (Android) | Driver and Garage screens, request workflows, map selection, status display, mechanic contact and external-link opening |
| Backend | Django, Django REST Framework | Authentication, authorization, rule-based diagnostics, matching, request status transitions, mechanic assignment validation and payment integration |
| Database | PostgreSQL | Accounts, vehicles, diagnostic records, garages, provider matches, requests, assigned-mechanic fields and payment state |
| Administration | Django Admin | Secured record management and garage approval |
| Breakdown/garage maps | `flutter_map`, OpenStreetMap, device location and place search | Interactive location selection and geographical matching inputs |
| Mechanic's shared location | Google Maps external sharing URL | Opens the mechanic-provided location sharing outside RoadAssist's map; RoadAssist is not the GPS streaming provider |
| Payment service | Stripe-hosted Checkout, signed webhooks (**test mode**) | Demonstration card checkout and backend-verified payment status |

The Flutter client communicates with role-protected REST endpoints; it does not directly access PostgreSQL. The backend authenticates requests and applies object-level access restrictions.

## Implemented Workflows

### Authentication and Accounts

The application supports registration, email verification, login, password recovery, profile images, account editing, and secure session cleanup. Changing the login email requires verification of the new email before activation. Driver and Garage accounts share session-management controls and account-security workflows.

### Driver Vehicles and Diagnostics

Drivers manage active and archived vehicles and select an eligible vehicle when reporting a breakdown. The structured questionnaire uses curated rules for preliminary troubleshooting recommendations and safety information. Drivers may skip diagnostics and request assistance directly. A completed diagnostic interaction does not automatically submit a service request.

### Garage Configuration and Rule-Based Matching

Garage Providers maintain business details, location, service capabilities, supported vehicles and makes, issue areas and available assistance types. Matching eligibility depends on account and garage approval, declared capabilities, availability, and distance. Offers can be accepted or rejected; unsuccessful offers may be retried on the same driver request under backend-controlled rules.

### Request Lifecycle and Mechanic Assignment

1. A Driver submits a service request for a vehicle at a selected breakdown location.
2. The backend produces offers for compatible and eligible garages.
3. A Garage Provider accepts an offer and can manage that assignment alongside other accepted jobs.
4. The garage assigns a mechanic, entering the mechanic's name, phone number, a supported Google Maps sharing URL, and a confirmation of consent to share those details with the Driver.
5. The garage must supply the required assignment information before advancing to **On the way**. When the job reaches that state, the Driver can open the external live-location sharing link. Subsequent progress states include **Arrived** and **In progress**.
6. The garage records the work performed and final service charge, marking the work as finished. The Driver reviews and confirms the completed work.
7. The completed request is subject to its payment state. In Done-tab request details, the Driver and Garage can still view the assigned mechanic's name and phone number, but the tracking URL is not provided after completion.

The backend limits each Driver to **one active assistance request**, regardless of how many vehicles are registered. Garages may handle **multiple concurrent jobs**. A completed but unpaid job blocks a new request until its payment obligation is resolved.

### Status Refresh and External Location Sharing

Driver My Requests and Garage Home/Jobs provide approximately **15-second foreground polling** for updated request and job states, with relevant user-triggered refresh paths. This gives status visibility without requiring push notifications, but is not a real-time GPS feed.

Mechanic location sharing is provided by **Google Maps**, not by RoadAssist's own telemetry infrastructure. The garage supplies an external link, which the Driver can open while the request is **On the way**. RoadAssist does not continuously receive, store, or calculate mechanic GPS movement. The application cannot independently confirm that an external link remains active, belongs to the named mechanic, or reflects a live position. The information shown in Google Maps depends on that service's sharing configuration.

A separate technical description is available in [Mechanic Assignment and Location Sharing](mechanic_assignment_and_location_sharing.md).

### Completion and Payments

RoadAssist uses Stripe-hosted Checkout **in test mode only**. The backend creates the checkout session and handles signed webhook events. Returning to the application from the browser is not sufficient evidence of a paid transaction; the backend's verified payment record determines payment status. The prototype does not process real card charges.

### Administration

Django Admin provides secured access to domain records and garage-approval workflows. It is distinct from the Driver and Garage interfaces. Administrative role checks and record permissions are enforced by Django.

## Privacy, Validation and Security Boundaries

- The API restricts request, garage, and mechanic details to authorized participants in the corresponding workflow.
- Mechanic contact sharing requires a garage-recorded consent confirmation. This is a provider assertion, not independent identity or consent verification by a third-party service.
- The assigned Google Maps URL is validated against permitted URL formats and hosts. Validation of a URL is **not** verification that location sharing is ongoing or that the Google account belongs to the named mechanic.
- Driver tracking access is status-dependent. Completed request details retain contact information for follow-up but omit the location-sharing URL.
- The Driver's payment confirmation and Stripe's backend webhook verification are distinct steps.
- This is an academic prototype; its controlled automated tests are not a production security or scalability certification.

## Development History

| Milestone | Delivered capability |
|---|---|
| Phase 0 | Independent final implementation workspace and project structure |
| Phase 3A | Relational design rationale and separation of diagnostic records from assistance requests |
| Phase 5B.6 | Secure authenticated mobile session lifecycle |
| Phase 5B.7 | Role-based mobile navigation |
| Phase 5C | Structured diagnostics, direct assistance, and eligibility restrictions |
| Phase 5D | Garage capabilities, approval-aware availability, and provider-job workflows |
| Phase 5E | Shared profile editing and secure login-email change |
| Phase 7 | Stripe test-mode Checkout, payment records, and webhook verification |
| Phase 7B | Secured Django Admin and provider approval management |
| Subsequent integration and UI refinements | Mechanic assignment and external sharing, status/contact visibility, request-card design, navigation, and regression coverage |

Historical milestone documents retain their original validation dates and test totals. They are records of development stages rather than current end-to-end test summaries. Django models and migrations are authoritative for the implemented schema.

## Verification and Evaluation

### Recorded Regression Results — 22 November 2026

| Check | Result |
|---|---|
| Flutter full test suite | **1,658 passing tests** |
| `flutter analyze` | **No issues found** |
| Django full test suite using PostgreSQL | **235 discovered: 234 passed, 1 skipped** |
| Mechanic-sharing backend tests | **18 passed** |
| Android testing | Role-specific flows, screens and navigation checked on physical device and emulator |

The one skipped Django test covers a SQLite-specific condition not applicable to the PostgreSQL testing configuration.

### Objective 5 Technical Evaluation

The [Objective 5 Technical Evaluation](objective5_technical_evaluation.md) reports separate local response-time measurements and controlled matching checks. In particular, its 30 predefined synthetic matching scenarios produced **30 expected outcomes**. This is scenario-level correctness for evaluated conditions, not a guarantee of 100% matching suitability in operational roadside assistance.

### User Acceptance Testing

User acceptance testing was conducted with 10 participants using a Google Forms questionnaire to evaluate the usability, functionality and overall satisfaction of RoadAssist.

| Evaluation metric | Result |
|---|---|
| Total participants | 10 |
| Driver-only participants | 5 |
| Garage Provider-only participants | 3 |
| Participants testing both roles | 2 |
| Successful task completion | 100% |
| Independent task completion | 70% |
| Overall general usability rating | 4.66/5 |
| Overall user satisfaction | 4.8/5 |
| Reported technical problems | None |

Participants provided positive feedback on the diagnostic guidance, organised request management, mechanic assignment, external location sharing and service charge review.

Areas identified for improvement included initial garage capability configuration and introductory guidance for new users.

Suggested future enhancements included push notifications, in-app messaging, estimated mechanic arrival times, additional payment methods, multilingual support, iOS compatibility, garage earnings summaries, mechanic management and dark mode.

These findings represent a preliminary evaluation involving a limited participant sample under controlled testing conditions. They do not establish usability or reliability across the wider population.

## Scope and Limitations

RoadAssist is a feature-complete **academic prototype**, not a commercial dispatch service. Rule-based diagnostics remain preliminary; external Google Maps links are not independently verified by the application; no internally hosted live GPS stream or push-notification service is provided; Stripe payments use test mode. Backend performance measurements and matching tests were completed under local, controlled conditions rather than production-scale concurrent load.

The authoritative implementation is in `backend/` and `mobile/`; this document describes the integrated state of the prototype at the stated documentation snapshot.
