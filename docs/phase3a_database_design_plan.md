# Phase 3A — Database Design Plan

## Project Title

A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers

## Purpose

This document plans the database structure before creating additional Django applications, models, migrations, APIs, or mobile application features.

The system supports three main roles:

- Driver
- Garage / Mechanic / Service Provider
- Administrator

The database design keeps `IssueReport` separate from `ServiceRequest`.

- An `IssueReport` records a driver’s reported vehicle problem and troubleshooting outcome.
- A `ServiceRequest` records an actual request for roadside assistance sent to a provider.

This separation is important because a driver may use troubleshooting guidance and solve the issue without requesting assistance.

---

## Existing Model

### User

The existing custom `accounts.User` model stores account information.

Main fields:

- `username` — unique account name.
- `email` — unique email address.
- `role` — Driver, Provider, or Administrator.
- `phone_number` — compulsory contact number used for driver/provider communication during roadside assistance.
- `is_email_verified` — records whether email verification has been completed.

Django also provides secure password storage, staff access, superuser access, and account activity status through `AbstractUser`.

---

## Proposed Models

### 1. Vehicle

Purpose: stores a vehicle owned by a driver.

Main fields:

- `driver` — foreign key to `User`; the driver who owns the vehicle.
- `registration_number` — vehicle registration or licence plate number.
- `make` — manufacturer, for example Toyota or Honda.
- `model` — vehicle model, for example Aqua or Civic.
- `year` — manufacturing year.
- `vehicle_type` — type such as car, motorcycle, van, SUV, or truck.
- `fuel_type` — petrol, diesel, hybrid, electric, or other.
- `is_active` — identifies the driver’s currently active vehicle.
- `created_at` — date and time the vehicle record was created.
- `updated_at` — date and time the vehicle record was last updated.

Relationship:

- One Driver can own many Vehicles.
- One Vehicle belongs to one Driver.

---

### 2. IssueCategory

Purpose: stores broad categories of vehicle issues.

Example categories:

- Engine problem
- Battery problem
- Tyre problem
- Brake problem
- Overheating
- Electrical problem
- Fuel problem
- Lockout or key problem
- Accident or towing need

Main fields:

- `name` — category name.
- `description` — simple explanation of the category.
- `is_active` — allows an administrator to hide unused categories without deleting old data.
- `created_at` — date and time created.

Relationship:

- One IssueCategory can have many FaultAreas and TroubleshootingRules.
- One IssueCategory can be linked to many IssueReports and ServiceRequests.

---

### 3. FaultArea

Purpose: stores a more specific possible problem area within an issue category.

Examples:

- Battery terminal
- Alternator
- Starter motor
- Flat tyre
- Radiator
- Brake fluid
- Spark plugs

Main fields:

- `issue_category` — foreign key to `IssueCategory`.
- `name` — fault-area name.
- `description` — simple explanation.
- `is_active` — allows the fault area to be enabled or disabled.

Relationship:

- One IssueCategory has many FaultAreas.
- One FaultArea belongs to one IssueCategory.
- One FaultArea can be linked to many troubleshooting rules, reports, capabilities, and matches.

---

### 4. TroubleshootingRule

Purpose: stores the rule-based diagnostic guidance shown to drivers.

Main fields:

- `issue_category` — foreign key to `IssueCategory`.
- `fault_area` — optional foreign key to `FaultArea`.
- `vehicle_type` — optional vehicle type to which the rule applies.
- `vehicle_make` — optional vehicle make to which the rule applies.
- `symptom_keywords` — words or symptoms used to identify the rule.
- `question` — question shown to the driver.
- `expected_answer` — answer needed for this rule to apply.
- `guidance` — safe troubleshooting guidance shown to the driver.
- `safety_warning` — safety message, when required.
- `severity_level` — low, medium, high, or emergency.
- `requires_assistance` — indicates whether professional assistance is recommended.
- `priority` — order used when more than one rule may apply.
- `is_active` — enables or disables the rule.
- `created_at` — date and time created.
- `updated_at` — date and time last updated.

Relationship:

- One IssueCategory can have many TroubleshootingRules.
- One FaultArea can have many TroubleshootingRules.
- A rule may apply to a general category even when no specific FaultArea is selected.

---

### 5. IssueReport

Purpose: stores the driver’s reported issue and the troubleshooting result.

Main fields:

- `driver` — foreign key to `User`; the driver who reported the issue.
- `vehicle` — foreign key to `Vehicle`; the affected vehicle.
- `issue_category` — foreign key to `IssueCategory`.
- `possible_fault_area` — optional foreign key to `FaultArea`.
- `description` — driver’s free-text description of the problem.
- `symptoms` — symptoms selected or entered by the driver.
- `location_latitude` — optional latitude of the reported location.
- `location_longitude` — optional longitude of the reported location.
- `location_text` — optional readable location or address.
- `troubleshooting_result` — summary of the system’s result.
- `recommended_action` — safe action recommended to the driver.
- `severity_level` — low, medium, high, or emergency.
- `is_resolved` — whether the driver reports that the issue was solved.
- `assistance_requested` — whether the driver chose to request provider assistance.
- `created_at` — date and time reported.
- `updated_at` — date and time last updated.

Relationship:

- One Driver can create many IssueReports.
- One Vehicle can have many IssueReports.
- One IssueReport may lead to zero or many ServiceRequests, but normally one active request is expected.
- An IssueReport can exist without any ServiceRequest.

---

### 6. ProviderProfile

Purpose: stores provider information for users whose role is Provider.

Main fields:

- `user` — one-to-one relationship with `User`.
- `business_name` — garage or service-provider business name.
- `provider_type` — garage, mechanic, towing provider, battery service, tyre service, or another provider type.
- `business_registration_number` — optional business registration reference.
- `description` — short description of services.
- `contact_phone` — business contact number.
- `service_area_text` — area served by the provider.
- `base_latitude` — provider base location latitude.
- `base_longitude` — provider base location longitude.
- `is_available` — whether the provider is currently available to receive requests.
- `is_verified` — whether an administrator has approved the provider profile.
- `average_rating` — later calculated or stored rating summary.
- `created_at` — date and time created.
- `updated_at` — date and time last updated.

Relationship:

- One Provider User has one ProviderProfile.
- One ProviderProfile can have many ProviderCapabilities.
- One ProviderProfile can receive many ServiceRequests and ProviderMatches.

---

### 7. ProviderCapability

Purpose: records which vehicle issues, fault areas, vehicle types, or services a provider can handle.

Main fields:

- `provider` — foreign key to `ProviderProfile`.
- `issue_category` — foreign key to `IssueCategory`.
- `fault_area` — optional foreign key to `FaultArea`.
- `vehicle_type` — optional supported vehicle type.
- `vehicle_make` — optional supported vehicle make.
- `service_description` — extra description of the capability.
- `is_active` — indicates whether this capability is currently offered.

Relationship:

- One ProviderProfile can have many ProviderCapabilities.
- A ProviderCapability can match a broad issue category or a specific fault area.

---

### 8. ServiceRequest

Purpose: records the actual roadside assistance request.

Main fields:

- `driver` — foreign key to `User`; the driver requesting help.
- `issue_report` — optional foreign key to `IssueReport`.
- `vehicle` — foreign key to `Vehicle`.
- `issue_category` — foreign key to `IssueCategory`.
- `possible_fault_area` — optional foreign key to `FaultArea`.
- `assigned_provider` — optional foreign key to `ProviderProfile`.
- `request_type` — diagnostic follow-up, direct assistance, towing, tyre help, battery help, or similar.
- `problem_summary` — concise request summary.
- `location_latitude` — latitude for this specific service request.
- `location_longitude` — longitude for this specific service request.
- `location_text` — readable location or address.
- `status` — current request status.
- `driver_contact_confirmed` — records that the driver permits contact for the request.
- `requested_at` — date and time requested.
- `accepted_at` — date and time accepted, if accepted.
- `completed_at` — date and time completed, if completed.
- `cancelled_at` — date and time cancelled, if cancelled.
- `updated_at` — date and time last updated.

Suggested status values:

- pending
- matching
- assigned
- accepted
- provider_en_route
- arrived
- in_progress
- completed
- cancelled
- rejected

Relationship:

- One Driver can create many ServiceRequests.
- One ServiceRequest may be created from one IssueReport, or directly without an IssueReport.
- One ServiceRequest can be assigned to zero or one ProviderProfile at a time.
- One ServiceRequest has many RequestStatusHistory records.
- One ServiceRequest can have many ProviderMatch records.
- One completed ServiceRequest may later have one PaymentRecord and one Feedback record.

---

### 9. RequestStatusHistory

Purpose: records the timeline of changes to a ServiceRequest.

Main fields:

- `service_request` — foreign key to `ServiceRequest`.
- `old_status` — previous request status.
- `new_status` — new request status.
- `changed_by` — optional foreign key to `User`; identifies who made the change.
- `note` — optional explanation, such as cancellation reason.
- `created_at` — date and time of the status change.

Relationship:

- One ServiceRequest has many RequestStatusHistory records.
- This provides an audit trail showing the request journey.

---

### 10. ProviderMatch

Purpose: records providers considered by the rule-based matching system.

Main fields:

- `service_request` — foreign key to `ServiceRequest`.
- `provider` — foreign key to `ProviderProfile`.
- `match_score` — numeric score calculated by matching rules.
- `match_reason` — readable explanation, such as matching issue category and provider capability.
- `distance_km` — optional calculated distance.
- `availability_score` — score based on provider availability.
- `capability_score` — score based on issue, fault area, and vehicle compatibility.
- `is_selected` — whether this provider was selected or assigned.
- `provider_response` — pending, accepted, rejected, or expired.
- `created_at` — date and time match was created.
- `responded_at` — date and time provider responded.

Relationship:

- One ServiceRequest can have many ProviderMatches.
- One ProviderProfile can appear in many ProviderMatches.
- Normally only one match should be marked as selected for an active request.

---

### 11. PaymentRecord

Purpose: stores Stripe test-payment information in a later phase.

Main fields:

- `service_request` — one-to-one relationship with `ServiceRequest`.
- `driver` — foreign key to `User`.
- `provider` — optional foreign key to `ProviderProfile`.
- `amount` — payment amount.
- `currency` — currency code, for example LKR.
- `payment_status` — pending, paid, failed, refunded, or cancelled.
- `stripe_payment_intent_id` — Stripe payment reference.
- `paid_at` — date and time payment succeeded.
- `created_at` — date and time created.
- `updated_at` — date and time last updated.

Important security note:

- Never store card number, CVV, or full card details in the RoadAssist database.
- Stripe handles sensitive card data.

Relationship:

- One ServiceRequest has zero or one PaymentRecord.
- This model is planned for a later Stripe test-payment phase.

---

### 12. Feedback

Purpose: stores driver feedback after assistance is completed.

Main fields:

- `service_request` — one-to-one relationship with `ServiceRequest`.
- `driver` — foreign key to `User`.
- `provider` — foreign key to `ProviderProfile`.
- `rating` — rating, normally 1 to 5.
- `comment` — optional written feedback.
- `created_at` — date and time submitted.
- `updated_at` — date and time last updated.

Relationship:

- One completed ServiceRequest has zero or one Feedback record.
- One ProviderProfile can receive many Feedback records.

---

## Main Model Relationships

User (Driver)
  ├── Vehicle
  ├── IssueReport
  └── ServiceRequest

IssueCategory
  ├── FaultArea
  ├── TroubleshootingRule
  ├── IssueReport
  ├── ProviderCapability
  └── ServiceRequest

Vehicle
  ├── IssueReport
  └── ServiceRequest

IssueReport
  └── ServiceRequest (optional)

User (Provider)
  └── ProviderProfile
        ├── ProviderCapability
        ├── ServiceRequest (assigned provider)
        ├── ProviderMatch
        └── Feedback

ServiceRequest
  ├── RequestStatusHistory
  ├── ProviderMatch
  ├── PaymentRecord (later)
  └── Feedback (later)

---

## Why IssueReport and ServiceRequest Are Separate

`IssueReport` records a vehicle problem and the result of rule-based troubleshooting.

A driver can:

1. Report an issue.
2. Receive safe troubleshooting guidance.
3. Mark the issue as resolved.
4. Leave without asking for provider assistance.

In this situation, an `IssueReport` exists but there is no `ServiceRequest`.

`ServiceRequest` exists only when the driver wants actual assistance. It may be created:

- after an `IssueReport` and unsuccessful troubleshooting; or
- directly, when the driver skips troubleshooting.

This separation prevents the database from treating every issue report as a paid or provider-related assistance request.

---

## Provider Privacy and Access Rules

A provider should see only the information required to decide whether they can help and to provide assistance.

### Provider can see after receiving or being assigned a request

- Service request identifier.
- Vehicle make, model, year, type, and relevant fuel type.
- Issue category, possible fault area, symptoms, and problem summary.
- Safety-relevant troubleshooting result.
- Service location needed to travel to the driver.
- Driver contact details only after the provider is selected or assigned.
- Current request status and relevant request timeline.


### Provider should not see

- Driver password or password-related information.
- Driver email verification details.
- Other drivers’ data.
- Other providers’ private information.
- Full account history unrelated to the request.
- Payment card details, CVV, or Stripe-sensitive payment data.
- Private internal administrator notes.
- Exact location before the provider is selected, unless the matching process requires limited location data and the driver has consented.

The API will later enforce these access rules. A provider must only access requests assigned to that provider or explicitly offered to that provider.

---

## Planned Django Apps

- `accounts` — already created; user accounts and roles.
- `vehicles` — Vehicle model.
- `diagnostics` — IssueCategory, FaultArea, TroubleshootingRule, and IssueReport.
- `providers` — ProviderProfile and ProviderCapability.
- `service_requests` — ServiceRequest and RequestStatusHistory.
- `matching` — ProviderMatch and matching logic.
- `payments` — PaymentRecord and Stripe integration later.
- `feedback` — Feedback model later.

---

## Recommended Build Order

1. Build `vehicles` first because IssueReports and ServiceRequests need vehicle details.
2. Build `diagnostics` next because rule-based troubleshooting is the core project feature.
3. Build `providers` to store provider profiles and capabilities.
4. Build `service_requests` after diagnostics and providers exist.
5. Build `matching` after ServiceRequest and ProviderCapability are available.
6. Add payments and feedback only after the core request flow works.

