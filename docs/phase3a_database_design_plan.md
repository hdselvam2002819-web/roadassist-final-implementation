# Phase 3A — Database Design and Domain Modelling

**Project:** RoadAssist — A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Milestone:** Initial relational data design

## Overview

Phase 3A established the domain model and relationship structure for RoadAssist before the core Django applications were implemented. This document records the *original design rationale*. The completed application follows the same central concepts, while the Django models and migrations in `backend/` define the authoritative implemented schema.

The design separated account identities, vehicles, diagnostic records, garage capabilities, service-request lifecycles, provider matching and payment records. The separation allows a driver to receive troubleshooting guidance without necessarily requesting roadside assistance.

## Domain Model

| Entity | Role in the design |
|---|---|
| `User` | Accounts with Driver, Provider or Administrator roles, email verification and contact information |
| `Vehicle` | Vehicles registered by drivers, including identification and compatibility details |
| `IssueCategory` | Broad classes of vehicle problems |
| `FaultArea` | More specific possible problem areas within an issue category |
| `TroubleshootingRule` | Curated diagnostic questions, conditions, guidance, severity and safety information |
| `IssueReport` | A driver's diagnostic attempt and its recorded outcome |
| `ProviderProfile` | Garage/business details, location, availability and administrator approval state |
| `ProviderCapability` | Vehicle types, makes, issue areas and assistance services supported by a garage |
| `ServiceRequest` | A request for actual roadside assistance, including location, status and assigned garage |
| `RequestStatusHistory` | Record of transitions through a request's lifecycle |
| `ProviderMatch` | Candidate garages, matching information, offers and provider responses |
| `PaymentRecord` | Payment status and references associated with a service request |
| `Feedback` | An additional feedback concept included in the initial design, not part of the implemented core workflow |

## Key Relationships

The initial design established these relationships:

- A Driver account owns multiple Vehicles and may create multiple IssueReports over time.
- A Vehicle may be referenced by diagnostic reports and assistance requests.
- An IssueCategory groups FaultAreas and is associated with diagnostic rules and reports.
- A Provider account has a related ProviderProfile and associated capabilities.
- A ServiceRequest may originate from an IssueReport or directly from a request to obtain assistance.
- A ServiceRequest can have a sequence of status-history entries and matching offers.
- An accepted service request is associated with a garage; payment information is recorded separately from request status.

## Separation of Diagnostics and Assistance

One of the main architectural decisions was to keep **`IssueReport` and `ServiceRequest` as different concepts**.

An `IssueReport` captures a reported issue and the outcome of structured troubleshooting. The driver may resolve the issue after reviewing guidance and leave without requesting professional assistance.

A `ServiceRequest` represents an explicit request for provider assistance. It may follow diagnostics or be initiated directly when the driver skips troubleshooting. This distinction prevents every diagnostic session from becoming an active garage job.

## Matching and Availability

The data model supports rule-based provider eligibility and selection using several attributes:

- Vehicle type, make and fuel compatibility.
- Issue category, potential fault area and assistance type.
- Garage capabilities, administrator approval and explicitly selected availability.
- Driver breakdown location and garage location.
- Provider responses to offers and the current request state.

These attributes support a traceable, server-controlled matching process rather than uncontrolled assignment to a provider.

## Request and Payment Integrity

The integrated application implements a number of safeguards consistent with the model's design objectives:

- One Driver account is limited to one active roadside assistance request at a time, regardless of vehicle.
- A Garage Provider can manage multiple concurrent jobs.
- Garage approval and availability are necessary for matching; approval does not itself switch availability on.
- Completion is first indicated by the garage and then confirmed by the driver.
- A completed but unpaid request blocks a new request until its payment obligation is resolved.
- Stripe payment state is determined from verified backend payment events, not merely from a browser return.

## Access and Privacy Boundaries

Django enforces role and ownership checks for application records. Driver and provider data are not made mutually visible merely because users are authenticated.

The intended access boundary limits garages to information needed for evaluating an offer or servicing an accepted job. Private authentication information, unrelated account records and sensitive payment-card data are outside the provider-facing data model. Stripe handles card details rather than RoadAssist storing them.

## Design Outcome

This phase provided the conceptual structure for the implemented backend modules covering accounts, vehicles, diagnostics, providers, matching, service requests and payments.

The original plan also considered additional concepts, such as Feedback. Conceptual entries are not automatically equivalent to implemented tables; the current Django models and migrations remain the source of truth for exact fields and relationships.
