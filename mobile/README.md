# RoadAssist — Flutter Mobile Application

## 1. Overview

RoadAssist is the Flutter mobile application developed for the final-year project:

**A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers**

The planned application will allow drivers to report vehicle problems, receive rule-based troubleshooting guidance, and request assistance from suitable service providers.

This mobile application communicates with a Django REST Framework backend.

The project is currently under development. The completed mobile functionality focuses primarily on authentication and secure session management. The full roadside assistance workflows and final Driver/Provider dashboards are not yet implemented.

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

### Authentication

- User Login and Registration interfaces.
- Email verification and related authentication flows.
- Forgot Password and Reset Password interfaces.
- Role-aware authenticated placeholder for Driver and Provider accounts.

### Session Management

- Session restoration using saved credentials.
- Controlled access-token renewal.
- Authentication state and lifecycle management.
- Handling of expired or invalid sessions.
- Protection against stale session operations.
- Recovery interfaces for session-restoration failures.

### Secure Logout

- Shared Logout action for Driver and Provider accounts.
- Immediate removal of authenticated content when Logout begins.
- Remote refresh-token revocation request to Django.
- Local credential deletion and verification.
- Safe handling when the backend is unavailable.
- Device-cleanup retry when local Logout cannot be verified.
- Prevention of duplicate Logout actions.
- Account-isolation and navigation safeguards.

A successful remote Logout response confirms revocation of the submitted refresh token. It does not necessarily invalidate an already-issued access token immediately.

## 4. Project Structure

The main mobile development folders include:

| Folder | Purpose |
|---|---|
| `lib/config/` | API configuration and application theme |
| `lib/models/` | Application data models |
| `lib/screens/` | Authentication and shared user interfaces |
| `lib/services/` | API communication, authentication, token storage and session coordination |
| `lib/state/` | Application session state |
| `test/` | Automated Flutter tests |
| `android/` | Android-specific configuration |

## 5. Development Setup

### Requirements

A development environment with Flutter, Dart, Android Studio, an Android emulator, and the RoadAssist Django backend is required.

### Start the Django Backend

Open a PowerShell terminal:

```powershell
cd C:\Projects\RoadAssist_Final_Implementation\backend
.\venv\Scripts\Activate.ps1
python manage.py runserver 127.0.0.1:8000
```

Keep the Django server running while testing backend-connected functionality.

### Start the Android Emulator

Open Android Studio and start the existing Android virtual device using Device Manager.

Identify the available emulator from a separate PowerShell terminal:

```powershell
cd C:\Projects\RoadAssist_Final_Implementation\mobile
flutter devices
```

Use the actual Android emulator device ID displayed.

### Run the Flutter Application

For the existing development emulator, the command is:

```powershell
flutter run --debug --no-pub -d emulator-5554 --dart-define=API_BASE_URL=http://10.0.2.2:8000
```

Replace `emulator-5554` if Flutter reports a different emulator ID.

The Android emulator uses `10.0.2.2` to access the host computer's Django development server.

The debug configuration permits local HTTP communication for development. This is not a production deployment configuration.

## 6. Testing

Run commands from the `mobile` folder.

### Static Analysis

```powershell
flutter analyze
```

### Complete Automated Test Suite

```powershell
flutter test
```

### Secure Logout Widget Tests

```powershell
flutter test test/secure_logout_widget_test.dart -r expanded
```

### Latest Verified Results

**Validation date: 4 November 2026**

| Test | Result |
|---|---|
| Flutter static analysis | No issues found |
| Complete Flutter test suite | 350 tests passed |
| Secure Logout widget tests | 27 tests passed |
| SessionGate tests | 5 tests passed |

Real-environment testing also verified successful Driver and Provider Login/Logout, persistence of local sign-out after app restart, Django refresh-token blacklisting, and offline Logout behavior.

Testing was performed using an Android 15 (API 35) emulator with the local Django backend.

## 7. Security and Development Notes

- Do not commit passwords, JWTs, API secrets, or environment credentials.
- Do not use the Django development server as a production server.
- Secure Logout includes local credential cleanup even when remote revocation cannot be confirmed.
- An unresolved external lifecycle-ownership edge case remains documented for future review.
- Dedicated Django Logout automated regression tests are still needed.
- Android secure-storage backup and restore policies require review before release.
- The current Android application is a development build, not a production-ready release.

## 8. Current Development Status

**Latest validated milestone:** Phase 5B.6 — Mobile Authentication and Secure Session Management.

Mobile authentication and secure-session functionality have passed the recorded development tests.

The remaining RoadAssist application features, including the final Driver and Provider dashboards, roadside issue reporting workflows, rule-based troubleshooting integration, provider matching, service requests, and payments, will be implemented in subsequent phases.

For detailed validation results and outstanding limitations, see:

`../docs/phase5b6_validation_note.md`

## 9. Project Context

This mobile application belongs to the RoadAssist final implementation and is developed separately from the earlier interim demonstration.

The interim prototype is retained only as evidence of earlier project progress.