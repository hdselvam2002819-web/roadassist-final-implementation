# RoadAssist Final Implementation

## Project Title

**A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers**

## Project Overview

RoadAssist is a mobile-based roadside assistance system being developed as a final-year Computer Science project.

The system aims to help urban drivers report vehicle issues, receive rule-based diagnostic troubleshooting guidance, and connect with suitable garages or mechanics.

The planned provider-matching process will consider:

- Reported vehicle issue type.
- Vehicle information.
- Provider capabilities.
- Provider availability.
- Driver and provider locations.

The project aims to reduce delays, improve the suitability of service-provider assignments, and make requesting roadside assistance easier for drivers.

**Development status:** The system is under active development. Authentication, secure mobile session management, and foundational role-based navigation have been implemented and validated. The complete roadside assistance workflows are not yet finished.

## Project Structure

| Directory | Purpose |
|---|---|
| `backend/` | Django backend, REST APIs, authentication, and application data models |
| `mobile/` | Flutter Android application |
| `docs/` | Project documentation, implementation notes, and validation records |
| `evidence_screenshots/` | Screenshots collected as implementation and testing evidence |

The final implementation is developed separately from the earlier interim demonstration.

## Main Technologies

| Technology | Purpose |
|---|---|
| Flutter and Dart | Android mobile application |
| Django and Python | Backend application |
| Django REST Framework | REST API development |
| JWT / SimpleJWT | Authentication and token management |
| SQLite | Development database |
| Google Maps Platform | Planned location and map integration |
| Stripe test mode | Planned payment workflow |
| Postman | API testing |
| Git and GitHub | Version control and project backup |

Some technologies listed above belong to later implementation phases and are not yet fully integrated.

## Development Status

RoadAssist is currently under active development.

### Completed Development Milestones

- Initial project structure and development environment setup.
- Django REST Framework backend foundation.
- Flutter Android application foundation.
- Custom user authentication and role management.
- Email verification and password-reset functionality.
- User profile-image functionality.
- Provider and service-request backend foundations.
- Mobile authentication interfaces and backend communication.
- Secure mobile session restoration and controlled token refresh.
- Secure Logout with local credential cleanup and server-side refresh-token revocation.
- Role-based mobile navigation for Driver, Provider, and Administrator accounts.
- Automated Flutter authentication, session-management, and role-navigation testing.

### Phase 5B.6 — Secure Mobile Session Management

This milestone established secure mobile session handling, including:

- Session restoration and controlled token renewal.
- Authentication-state management.
- Secure Logout and local credential cleanup.
- Django refresh-token revocation.
- Offline Logout handling.
- Session-recovery and account-isolation safeguards.

**Validated results:**

- Flutter static analysis: No issues found.
- Complete Flutter test suite: 350 tests passed.
- Driver and Provider online Logout: Verified with Django.
- Refresh-token blacklisting: Verified for both roles.
- Offline Logout and restart behavior: Verified on Android 15 (API 35).

Detailed results and limitations are recorded in:

`docs/phase5b6_validation_note.md`

### Phase 5B.7 — Role-Based Navigation

**Latest validated milestone — 4 November 2026**

This milestone replaced the shared authenticated placeholder with role-specific mobile presentation screens.

| Account role | Authenticated destination |
|---|---|
| `driver` | Driver Home |
| `provider` | Provider Home |
| `admin` | Administrator Information |
| Unsupported role | Safe unsupported-account information |

The implementation retains the existing shared authentication, secure session management, Logout, and recovery workflows.

**Validated results:**

- Flutter static analysis: No issues found.
- Complete Flutter test suite: **378 tests passed**.
- Dedicated role-navigation tests: 27 passed.
- Secure Logout widget tests: 27 passed.
- SessionGate tests: 6 passed.
- Runtime session-controller tests: 31 passed.
- Driver, Provider, and Administrator Login and role-specific presentation: Verified on Android.
- Online Logout for all three account roles: Verified with Django.
- Driver and Provider session restoration: Verified.
- Offline Logout and restart protection: Verified.
- Back-navigation protection after Logout: Verified.
- Driver Home enlarged-text layout: Verified.

Testing used an **Android 15 (API 35) emulator** with the local Django backend.

Four Phase 5B.7 screenshot files were saved and verified:

- `phase5b7_driver_home.png`
- `phase5b7_provider_home.png`
- `phase5b7_admin_information.png`
- `phase5b7_large_text_layout.png`

The first three are in `evidence_screenshots/05_frontend_screens/`, and the fourth is in `evidence_screenshots/10_validation_testing/`.

Detailed implementation results, manual testing, screenshot evidence, and outstanding limitations are recorded in:

`docs/phase5b7_validation_note.md`

**GitHub status:** Phase 5B.7 implementation, testing, and documentation have been completed. Refer to the repository's Git history for the latest committed milestone.

## Upcoming Development

The next implementation stages will extend the validated authentication and role-based presentation foundation.

Remaining work includes:

- Full Driver and Provider dashboards.
- Driver and Provider profile functionality.
- Vehicle management.
- Roadside issue reporting.
- Rule-based troubleshooting and diagnostic guidance.
- Provider matching and service-request workflows.
- Google Maps and location integration.
- Stripe test-payment workflow.
- Phase 7B — Administrator Dashboard / Django Admin Finalization.
- Final integration testing, usability testing, and user acceptance testing.
- Final project documentation and evaluation.

The implementation roadmap may be refined as development and testing progress.

## Security and Known Limitations

RoadAssist remains a development-stage application.

Important limitations include:

- Offline Logout can clear local credentials without confirming server-side token revocation.
- Blacklisting a refresh token does not necessarily invalidate an already-issued access token immediately.
- An external session-lifecycle ownership edge case remains under review.
- Dedicated automated Django Logout and blacklist regression tests are still required.
- Android secure-storage backup and restore policies require further review.
- Mobile role-specific presentation does not replace backend authorization checks.
- The Driver and Provider screens are foundations, not completed dashboards.
- A complete accessibility audit and final user acceptance testing have not yet been performed.

**Passing development tests does not mean the entire RoadAssist system is finished or production-ready.**

## Mobile Application Documentation

For Flutter development setup, Android emulator configuration, mobile functionality, testing commands, and detailed validation results, see:

`mobile/README.md`

## Important Project Note

This repository contains the final RoadAssist implementation.

The earlier interim prototype was developed separately and is retained only as evidence of previous project progress. The interim prototype is not reused or modified as part of this final implementation.