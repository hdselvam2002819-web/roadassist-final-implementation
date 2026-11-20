# RoadAssist

**A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers**

RoadAssist is an Android application that helps drivers respond to vehicle breakdowns through structured, rule-based diagnostic guidance and connections to suitable roadside assistance providers. It brings vehicle management, issue reporting, garage matching, job tracking, and test-mode online payments into a single system.

The application includes dedicated experiences for **Drivers** and **Garage Providers**, supported by a **Django administration interface**.

## Application Features

### Driver

- **Account management:** Registration, email verification, secure login and logout, password recovery, profile photos, and account editing with verified email changes.
- **Vehicle management:** Add, view, and manage vehicles with details relevant to diagnostics and provider matching.
- **Guided diagnostics:** Report a vehicle issue, answer structured questions, and receive preliminary troubleshooting and safety guidance based on predefined rules.
- **Direct assistance:** Request professional help without completing the diagnostic questionnaire when immediate assistance is preferred.
- **Breakdown location:** Select the vehicle's location using an interactive map and location-search tools.
- **Roadside assistance requests:** Submit requests and view their status, assigned garage information, and relevant contact details.
- **Completion and payment:** Confirm that the garage has finished the job and complete a card payment through Stripe Checkout in test mode.

### Garage Provider

- **Garage profile:** Set up and maintain business information, contact details, and a service location.
- **Service capabilities:** Specify supported vehicle types, vehicle makes, fuel types, issue categories, fault areas, and assistance services.
- **Availability management:** Control whether the garage is available for matching, subject to administrator approval.
- **Incoming offers:** Review, accept, or reject compatible roadside assistance requests.
- **Job management:** Track active jobs, update service progress, and review completed work. A garage can manage multiple concurrent jobs.
- **Driver communication:** Access relevant request and driver contact information according to the request's state.

### Administrator

RoadAssist uses the secured Django Admin interface to manage application records and administrative workflows, including:

- User accounts and garage provider registrations.
- Provider approval and relevant business information.
- Vehicles, diagnostic categories, fault areas, and troubleshooting rules.
- Roadside assistance requests, status histories, and provider matching records.
- Payment records and associated transaction states.

## Rule-Based Diagnostics and Provider Matching

RoadAssist uses predefined rules rather than AI-generated mechanical diagnoses. Diagnostic responses provide **preliminary guidance** and appropriate safety information; they do not replace professional vehicle inspection.

When roadside assistance is requested, the backend evaluates potential garages using relevant criteria such as:

- Vehicle type, make, and fuel compatibility.
- Reported issue category, possible fault area, and assistance needs.
- Garage service capabilities, administrator approval, and availability.
- Distance between the selected breakdown location and the garage.

The matching workflow records offers and provider responses. If available offers are unsuccessful, the driver can retry matching on the existing request, subject to the system's retry rules.

## Roadside Assistance Workflow

1. The driver selects a vehicle and reports a breakdown, either through guided diagnostics or direct assistance.
2. The driver selects the breakdown location and submits an assistance request.
3. The system identifies compatible, available, approved garages and issues matching offers.
4. A garage accepts an offer and updates the job as assistance progresses.
5. The garage marks the work as finished, and the driver confirms completion.
6. The driver opens Stripe-hosted Checkout to perform a **test card payment**.
7. The backend verifies payment events through Stripe webhooks and updates the request's payment status.

### Core Workflow Rules

- A Driver account may have **only one active roadside assistance request at a time**, regardless of the number of registered vehicles.
- A garage may manage multiple jobs, but only approved and available garages are eligible for matching.
- Diagnostic guidance does not automatically create an assistance request.
- A completed but unpaid job prevents the driver from opening another assistance request until its payment requirement is resolved.
- Returning from the payment page does not, by itself, mark a transaction as paid; payment confirmation is handled by the backend.
- Request access and sensitive details are restricted by authentication, account role, ownership, and workflow state.

## Technology Stack

| Component | Technology |
|---|---|
| Mobile application | Flutter, Dart (Android) |
| Backend | Python, Django, Django REST Framework |
| Database | PostgreSQL |
| Authentication | JWT / SimpleJWT, token blacklisting, secure mobile token storage |
| Maps and location | `flutter_map`, OpenStreetMap-based map tiles, device location, and place search |
| Online payments | Stripe Checkout and webhook verification (**test mode**) |
| Administration | Django Admin |
| API and automated testing | Postman, Django test framework, Flutter test framework |
| Development and version control | VS Code, Android Studio, Git, GitHub |

## System Architecture

RoadAssist follows a client-server architecture:

- The **Flutter Android application** provides Driver and Garage interfaces and communicates with backend REST endpoints.
- The **Django REST Framework backend** handles authentication, authorization, diagnostics, matching, request state transitions, and payment processing.
- **PostgreSQL** stores the application's structured data.
- **Django Admin** provides authenticated administrative management.
- **External services** support maps/location functionality and Stripe's test-mode payment checkout.

## Repository Structure

| Directory | Contents |
|---|---|
| `backend/` | Django project, REST APIs, data models, migrations, business logic, and backend tests |
| `mobile/` | Flutter Android application, UI components, services, and automated tests |
| `docs/` | Technical design and development milestone documentation |
| `README.md` | Application overview |

## Testing and Verification

The application has been checked through automated tests and Android device testing covering authentication, session management, vehicle and profile workflows, diagnostics, request handling, garage operations, navigation, and payment integration.

The final UI-polish regression run reported:

- **1,637 Flutter tests passed.**
- **`flutter analyze`: No issues found.**
- Driver and Garage interfaces visually checked on Android devices.

## Payment Environment

**RoadAssist integrates Stripe in test mode only.** The Checkout and webhook workflow demonstrates online card-payment processing without collecting live card payments. RoadAssist is an implemented academic prototype and is not presented as a deployed commercial roadside assistance service.
