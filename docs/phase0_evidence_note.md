# Phase 0 — Project Foundation and Repository Setup

**Project:** RoadAssist — A Rule-Based Roadside Assistance and Diagnostic Matching System for Urban Drivers
**Milestone:** Initial project foundation

## Overview

Phase 0 established the development workspace for RoadAssist, an Android-based roadside assistance prototype combining rule-based diagnostic guidance, suitable garage matching and end-to-end service-request management.

The final application was developed in its own workspace, separately from the earlier interim demonstration. This separation provided a clear implementation history and allowed the final system to adopt its own architecture and codebase.

## Repository Organization

The repository was organized into distinct areas with responsibilities aligned to the application's client-server architecture.

| Location | Responsibility |
|---|---|
| `backend/` | Django project, REST endpoints, domain models, migrations, services and backend tests |
| `mobile/` | Flutter Android application, reusable interface components, client services and widget tests |
| `docs/` | Architecture decisions and dated development milestone records |
| `README.md` | Application overview and repository entry point |

## Foundation Decisions

- **Separate mobile and backend applications.** The Flutter client communicates with Django through a REST API rather than accessing database records directly.
- **Role-oriented workflows.** Driver, Garage Provider and Administrator capabilities are separated according to their responsibilities.
- **Explicit rule-based behaviour.** Troubleshooting guidance and provider matching are implemented as controlled application logic, not generated mechanical diagnoses.
- **Version-controlled source.** Git and GitHub provide a development history for application code, tests and documentation.
- **Modular implementation.** Authentication, vehicles, diagnostics, providers, matching, service requests and payments are organized into dedicated backend concerns.

## Result

The completed foundation supported development of the integrated RoadAssist Android application, Django REST backend, PostgreSQL persistence and secured Django Admin interface.

Phase 0 records the project's initial organization. The root [README](../README.md) and [Application Implementation Overview](application_implementation_overview.md) describe the completed application.
