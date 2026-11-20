# RoadAssist — Application Implementation Overview

**Application:** A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Implementation baseline:** Flutter Android application, Django REST API, PostgreSQL, Django Admin and Stripe Checkout in test mode

## Overview

RoadAssist is an integrated Android roadside-assistance prototype with distinct Driver and Garage Provider workflows, a secured Administrator interface and a rule-based backend.

The application supports the progression from vehicle-issue reporting to structured diagnostic guidance, garage matching, service delivery, driver confirmation and test-mode card payment. Rule-based decisions and workflow constraints are enforced by the backend rather than relying solely on the mobile interface.

## Architecture

| Layer | Implementation | Responsibility |
|---|---|---|
| Mobile client | Flutter and Dart | Driver and Garage screens, account interactions, diagnostic forms, request tracking and location selection |
| API and business logic | Django and Django REST Framework | Authentication, validation, diagnostic rules, matching, authorization, request lifecycle and payments |
| Data persistence | PostgreSQL | Accounts, vehicles, diagnostic records, garages, service requests, matching records and payment state |
| Administration | Django Admin | Authorized management of domain records and provider approval |
| Location | `flutter_map`, map tiles and location services | Breakdown location selection, garage locations and geographic matching information |
| Payment | Stripe-hosted Checkout and signed webhooks, test mode | Simulated card payments and trusted payment-state updates |

## Implemented Workflows

### Authentication and Account Management

RoadAssist implements account registration, email verification, sign-in, password recovery, secure session handling, profile images and profile editing. Login-email changes require re-verification before the new address becomes the account's active login email. Driver and Garage accounts share secure Logout and token-cleanup controls.

### Driver Vehicle and Diagnostic Flow

Drivers can manage vehicles, select a vehicle when reporting an issue and follow predefined diagnostic questions. The system provides preliminary troubleshooting recommendations and safety guidance. A driver may instead skip diagnostics and request direct assistance; diagnostics do not automatically create a garage job.

### Garage Configuration and Matching

Garage Providers maintain business information, geographic location, capabilities and availability. Administrator approval is required for matching eligibility. Matching considers supported vehicles, vehicle makes, fuel types, fault areas, requested assistance and proximity. Garage offers can be accepted or rejected, and unsuccessful offers can be retried for the existing driver request under controlled retry rules.

### Service-Request Lifecycle

The driver submits an assistance request associated with a vehicle and a breakdown location. A compatible garage can accept the offer, communicate relevant job progress and mark work as finished. The driver confirms completion before payment.

The system enforces one active request per Driver account, while a Garage Provider may manage multiple active jobs. A completed unpaid job prevents the driver from creating another request until the outstanding payment state is resolved.

The Driver request screens and Garage job screens support status visibility and foreground periodic refresh to reflect workflow changes without requiring constant manual navigation.

### Payments

RoadAssist uses Stripe-hosted Checkout **in test mode**. The backend creates the checkout session and processes signed Stripe webhook events. Payment success is established by verified backend records, not by a browser returning to the mobile application. The payment flow is a demonstration of online card processing and does not charge real cards.

### Administration

Django Admin provides secured access to account, garage, diagnostic, vehicle, service-request, matching and payment records, including the garage approval workflow. Administrative actions are separate from the ordinary Driver and Garage interfaces.

## Milestone Development History

| Milestone | Delivered capability |
|---|---|
| Phase 0 | Separate final implementation workspace and project structure |
| Phase 3A | Conceptual relational model and separation of diagnostics from assistance |
| Phase 5B.6 | Secure authenticated mobile session lifecycle |
| Phase 5B.7 | Validated role-specific mobile navigation |
| Phase 5C | Structured diagnostics, direct-assistance paths and driver eligibility rules |
| Phase 5D | Garage capabilities, approval-aware availability and provider-job workflows |
| Phase 5E | Shared profile editing and secure login-email changes |
| Phase 7 | Stripe test-mode Checkout, payment records and webhook verification |
| Phase 7B | Secured Django Admin and garage approval management |
| Final UI polish | Consistent Driver/Garage interface, navigation, readability and visual styling |

## Verification

The integrated Flutter application has undergone automated widget, service and session regression testing as well as Android device checks. The final UI-polish run reported **1,637 passing Flutter tests** and **no issues from `flutter analyze`**.

Automated checks cover authentication, navigation, diagnostic behaviour, request-state handling, matching-related interfaces, provider workflows, account editing and payment integration. Django also includes automated backend tests for the implemented APIs and business rules.

## Scope

RoadAssist is a completed **academic application prototype**, not a public roadside-assistance network or production commercial payment service. Diagnostic outputs are preliminary rule-based guidance, not a substitute for a qualified mechanic's inspection. Stripe remains in test mode.

The application's completed source-of-truth implementation is maintained in the `backend/` and `mobile/` directories. Historical milestone documents describe their respective development stages and therefore retain their original dated validation totals.
