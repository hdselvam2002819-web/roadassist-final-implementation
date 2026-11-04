# RoadAssist — Flutter Mobile Application

## 1. Overview

RoadAssist is the Flutter mobile application developed for the final-year project:

**A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers**

The planned application will allow drivers to report vehicle problems, receive rule-based troubleshooting guidance, and request assistance from suitable service providers.

This mobile application communicates with a Django REST Framework backend.

The project is currently under development. The completed mobile functionality focuses primarily on authentication, secure session management, and role-based navigation.

The application now provides separate authenticated presentation screens for Driver, Provider, and Administrator accounts. These are development-stage foundations rather than the final dashboards.

The full roadside assistance workflows have not yet been implemented.

## 2. Technology Stack

| Component | Technology |
|---|---|
| Mobile framework | Flutter |
| Programming language | Dart |
| Target platform | Android |
| Backend | Django REST Framework |
| Authentication | JWT authentication |
| Local credential storage | flutter_secure_storage |
| HTTP communication | Dio |
| Session state management | Provider / ChangeNotifier |
| Development emulator | Android 15 (API 35) |
| Development API | Local Django server |

Additional technologies, including Google Maps, will be integrated as development progresses.

## 3. Implemented Mobile Functionality

### 3.1 Authentication

- User Login and Registration interfaces.
- Email verification and related authentication flows.
- Forgot Password and Reset Password interfaces.
- Authenticated navigation based on the validated account role.
- Separation of authenticated and unauthenticated application content.

### 3.2 Session Management

- Session restoration using saved credentials.
- Controlled access-token renewal.
- Authentication state and lifecycle management.
- Handling of expired or invalid sessions.
- Protection against stale session operations.
- Recovery interfaces for session-restoration failures.
- Account isolation during session transitions and account switching.

### 3.3 Secure Logout

- Shared Logout action for Driver, Provider, and Administrator accounts.
- Immediate removal of authenticated content when Logout begins.
- Remote refresh-token revocation request to Django.
- Local credential deletion and verification.
- Safe handling when the backend is unavailable.
- Device-cleanup retry when local Logout cannot be verified.
- Prevention of duplicate Logout actions.
- Account-isolation and navigation safeguards.
- Back-navigation protection after Logout.

A successful remote Logout response confirms revocation of the submitted refresh token. It does not necessarily invalidate an already-issued access token immediately.

When Django is unavailable, RoadAssist can complete locally verified sign-out while clearly reporting that server-side revocation was not confirmed.

### 3.4 Role-Based Navigation — Phase 5B.7

Phase 5B.7 introduced separate authenticated presentation screens for the application's supported user roles.

| Validated role | Mobile destination |
|---|---|
| `driver` | Driver Home |
| `provider` | Provider Home |
| `admin` | Administrator Information |
| Unsupported role | Safe unsupported-account information |

**Driver Home**

Implemented in:

`lib/screens/driver/driver_home_screen.dart`

Provides:

- Driver Home heading.
- Welcome message with the authenticated username.
- Driver account information.
- Informational content about upcoming Driver features.

**Provider Home**

Implemented in:

`lib/screens/provider/provider_home_screen.dart`

Provides:

- Provider Home heading.
- Welcome message with the authenticated username.
- Provider account information.
- Informational content about upcoming Provider features.

**Administrator Information**

Implemented in:

`lib/screens/admin/admin_info_screen.dart`

Provides:

- Administrator identification.
- Welcome message.
- Information explaining that administrator management is handled through the RoadAssist admin interface.

The mobile application does not provide administrator-management functionality.

The secured Django Admin experience is scheduled for Phase 7B.

**Role-selection safeguards**

- Role-based content is selected through the existing authenticated SessionGate.
- The validated account identity determines the displayed role.
- Unknown or unsupported roles do not default to Driver or Provider.
- Account identity changes cause authenticated content to be rebuilt appropriately.
- The existing shared Logout and recovery behaviors are preserved.
- Presentation-level role navigation does not replace Django backend authorization.

The Driver and Provider screens are currently presentation foundations. Their complete business workflows remain scheduled for later phases.

## 4. Project Structure

The main mobile development folders include:

| Folder | Purpose |
|---|---|
| `lib/config/` | API configuration and application theme |
| `lib/models/` | Application data models |
| `lib/screens/` | Authentication, role-specific screens, and shared interfaces |
| `lib/screens/driver/` | Driver-specific presentation screens |
| `lib/screens/provider/` | Provider-specific presentation screens |
| `lib/screens/admin/` | Administrator information screen |
| `lib/services/` | API communication, authentication, token storage, and session coordination |
| `lib/state/` | Application session state |
| `test/` | Automated Flutter tests |
| `android/` | Android-specific configuration |

## 5. Development Setup

### 5.1 Requirements

A development environment with Flutter, Dart, Android Studio, an Android emulator, and the RoadAssist Django backend is required.

### 5.2 Start the Django Backend

Open a PowerShell terminal:

```powershell
cd C:\Projects\RoadAssist_Final_Implementation\backend
.\venv\Scripts\Activate.ps1
python manage.py runserver 127.0.0.1:8000
```

Keep the Django server running while testing backend-connected functionality.

### 5.3 Start the Android Emulator

Open Android Studio and start the existing Android virtual device using Device Manager.

Identify the available emulator from a separate PowerShell terminal:

```powershell
cd C:\Projects\RoadAssist_Final_Implementation\mobile
flutter devices
```

Use the actual Android emulator device ID displayed.

### 5.4 Run the Flutter Application

For the existing development emulator, the command is:

```powershell
flutter run --debug -d emulator-5554 --dart-define=API_BASE_URL=http://10.0.2.2:8000
```

Replace `emulator-5554` if Flutter reports a different emulator ID.

The Android emulator uses `10.0.2.2` to access the host computer's Django development server.

The debug configuration permits local HTTP communication for development. This is not a production deployment configuration.

## 6. Testing

Run the following commands from the `mobile` folder.

### 6.1 Static Analysis

```powershell
flutter analyze
```

### 6.2 Complete Automated Test Suite

```powershell
flutter test
```

### 6.3 Role-Based Navigation Tests

```powershell
flutter test test/role_navigation_test.dart -r expanded
```

### 6.4 Secure Logout Widget Tests

```powershell
flutter test test/secure_logout_widget_test.dart -r expanded
```

### 6.5 SessionGate Tests

```powershell
flutter test test/session_gate_test.dart -r expanded
```

### 6.6 Runtime Session Controller Tests

```powershell
flutter test test/runtime_session_controller_test.dart -r expanded
```

### 6.7 Latest Verified Results

**Validation date: 4 November 2026**

| Test | Result |
|---|---|
| Flutter static analysis | No issues found |
| Complete Flutter test suite | 378 tests passed |
| Role-based navigation tests | 27 tests passed |
| Secure Logout widget tests | 27 tests passed |
| SessionGate tests | 6 tests passed |
| Runtime session-controller tests | 31 tests passed |

The complete Flutter test suite increased from 350 passing tests at the end of Phase 5B.6 to 378 passing tests after Phase 5B.7.

### 6.8 Android and Django Integration Verification

Development-stage verification was performed using an Android 15 (API 35) emulator and the local Django backend.

The following scenarios passed manual verification:

- Driver Login and Driver Home presentation.
- Provider Login and Provider Home presentation.
- Administrator Login and Administrator Information presentation.
- Correct username and role identification.
- Absence of other roles' content in each destination.
- Driver and Provider session restoration.
- Online Logout for Driver, Provider, and Administrator.
- Confirmed HTTP 200 responses for tested online Logout requests.
- Back-navigation protection following Logout.
- Preservation of local sign-out after reopening the application.
- Offline Logout with an accurate server-revocation warning.
- Driver Home readability and usability with enlarged Android text settings.

Automated tests additionally covered unknown roles, role and account changes, session restoration, narrow layouts, enlarged text, and existing session-management protections.

### 6.9 Phase 5B.7 Screenshot Evidence

Four screenshot files were verified during the milestone evidence audit.

| Screenshot | Purpose |
|---|---|
| `phase5b7_driver_home.png` | Driver Home presentation |
| `phase5b7_provider_home.png` | Provider Home presentation |
| `phase5b7_admin_information.png` | Administrator Information presentation |
| `phase5b7_large_text_layout.png` | Enlarged-text layout verification |

The first three screenshots are stored in:

`../evidence_screenshots/05_frontend_screens/`

The enlarged-text screenshot is stored in:

`../evidence_screenshots/10_validation_testing/`

Additional manual verification was performed for session restoration, online and offline Logout, and Back-navigation protection. Separate screenshots were not saved for every test scenario.

## 7. Security and Development Notes

- Do not commit passwords, JWTs, API secrets, or environment credentials.
- Do not use the Django development server as a production server.
- Secure Logout includes local credential cleanup even when remote revocation cannot be confirmed.
- Offline local sign-out does not prove that Django revoked the submitted refresh token.
- Refresh-token revocation does not necessarily invalidate an already-issued access token immediately.
- An unresolved external lifecycle-ownership edge case remains documented for future review.
- Dedicated Django Logout automated regression tests are still needed.
- Android secure-storage backup and restore policies require review before release.
- Role-specific mobile presentation does not replace backend authorization checks.
- The current Android application is a development build, not a production-ready release.

## 8. Current Development Status

**Latest validated milestone:** Phase 5B.7 — Role-Based Navigation.

### Completed Development Milestones

**Phase 5B.6 — Mobile Authentication and Secure Session Management**

Established secure session handling, session restoration, token renewal, Logout, recovery behavior, and account isolation.

Validation baseline: 350 Flutter tests passed.

**Phase 5B.7 — Role-Based Navigation**

Introduced Driver Home, Provider Home, and Administrator Information screens under the existing SessionGate.

Validated role selection, unsupported-role handling, authentication-state protection, Logout preservation, session restoration, and responsive presentation.

Validation baseline: 378 Flutter tests passed, with no static-analysis issues.

The Phase 5B.7 documentation and GitHub backup are being finalized.

### Remaining Development Work

The following functionality is planned for subsequent phases:

- Full Driver dashboard and workflows.
- Full Provider dashboard and workflows.
- Vehicle management.
- Roadside issue reporting.
- Rule-based troubleshooting integration.
- Provider matching and service requests.
- Google Maps integration.
- Stripe test-payment workflows.
- Phase 7B Django Admin finalization.
- Final integration testing and user acceptance testing.

For detailed milestone results and limitations, see:

- `../docs/phase5b6_validation_note.md`
- `../docs/phase5b7_validation_note.md`

## 9. Project Context

This mobile application belongs to the RoadAssist final implementation and is developed separately from the earlier interim demonstration.

The interim prototype is retained only as evidence of earlier project progress.