# Phase 5B.7 — Role-Based Mobile Navigation

**Project:** RoadAssist — A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Validation date:** 4 November 2026
**Milestone result:** Validated

## Overview

Phase 5B.7 introduced role-specific authenticated destinations in the Flutter Android application. It built on Phase 5B.6's secure session architecture and established separate presentation paths for Driver, Garage Provider and Administrator accounts.

This is a record of the navigation milestone as tested on 4 November 2026. The initial screens were subsequently expanded into the integrated RoadAssist application.

## Role-Specific Destinations

| Validated account role | Mobile destination |
|---|---|
| `driver` | Driver Home |
| `provider` | Provider Home |
| `admin` | Administrator Information |
| Unsupported role | Safe unsupported-account presentation |

The Administrator Information destination identifies that administrative functions are handled through the secured Django Admin interface. Role-specific mobile presentation does not grant database or API permissions by itself.

## Implementation

The authenticated shell in `mobile/lib/main.dart` uses the validated account role to select an appropriate destination. The implementation preserved shared session restoration, protected-route behaviour, Logout confirmation and secure cleanup.

Role-related widget identity and lifecycle handling reduce the risk of displaying content from a previous account after switching sessions. Unknown or incorrectly formed roles do not receive Driver or Provider access by default.

The initial Driver and Provider Home screens provided distinct account context and responsive layouts. Their role-specific navigation subsequently supported the completed vehicle, diagnostics, roadside-request, garage-job and profile workflows.

## Validation Results

| Check | Recorded result |
|---|---|
| Flutter static analysis | No issues found |
| Complete Flutter test suite | **378 passed** |
| Dedicated role-navigation tests | 27 passed |
| SessionGate tests | 6 passed |
| Runtime session-controller tests | 31 passed |
| Secure Logout widget tests | 27 passed |

The milestone increased the full Flutter test count from 350 tests in Phase 5B.6 to 378 tests in Phase 5B.7.

## Verified Behaviours

- Correct authenticated destination for Driver, Provider and Administrator roles.
- Safe handling of unsupported or invalid role data.
- No protected content presented before identity validation.
- Correct role selection based on validated backend account information.
- Session restoration without leaking content between accounts.
- Successful online Logout and navigation protection after sign-out.
- Locally completed Logout when the Django backend was unavailable, without falsely claiming remote token revocation.
- Responsive Driver presentation on narrow screens and with enlarged system text.

The integration checks used an Android 15 (API 35) emulator, the Flutter application and the Django REST backend.

## Architectural Boundaries

Role-based navigation is a **presentation decision**. Backend API permissions and object ownership remain the enforcement points for access to vehicles, requests, profiles and other protected records.

The mobile Administrator destination is informational. Administrative management is provided by Django Admin using its separate staff and superuser authorization controls.

JWT access tokens and refresh tokens have different lifecycles; successful refresh-token blacklisting does not inherently mean an issued access token is immediately invalid.

## Milestone Outcome

Phase 5B.7 validated role-specific entry points, session continuity, safe account switching and shared secure Logout. It concluded with **378 passing Flutter tests** and no reported analyzer issues. These components became the navigation foundation for the completed RoadAssist Android experience.
