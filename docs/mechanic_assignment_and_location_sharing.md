# Mechanic Assignment and External Location Sharing

**System:** RoadAssist
**Implementation:** Garage-managed mechanic assignment and Google Maps live-location sharing links
**Documentation snapshot:** 22 November 2026

## Purpose and Scope

RoadAssist enables the garage assigned to a roadside assistance request to identify the mechanic attending the job and provide a way for the Driver to view a location shared through Google Maps during travel.

This feature is an **integration with Google Maps sharing**, **not a RoadAssist-built live GPS tracking service**. RoadAssist does not continuously acquire, transmit, or persist GPS location updates from the mechanic's device. The application stores a garage-supplied link and controls when that link is made available to the Driver.

A Garage Provider account represents the garage business or operator. The prototype does not create separate authenticated RoadAssist accounts for individual mechanics.

## Assignment Workflow

1. The Garage Provider accepts a compatible assistance request.
2. The garage opens the **Assign Mechanic** form and records the mechanic's name, telephone number, and a Google Maps live-location sharing URL.
3. The garage confirms that the mechanic has agreed to share the supplied contact and location information with the Driver.
4. RoadAssist validates and stores the assignment. The required mechanic-assignment fields must be present before the garage can advance the request to **On the way**.
5. During **On the way**, the Driver sees the assigned mechanic's contact information and can select **Track Mechanic** to open the external sharing link.
6. The garage updates progress as the mechanic arrives and performs the work. Completed jobs preserve the mechanic's name and phone number as historical service contact details, without providing the tracking URL.

The garage can update the assigned mechanic details through the supported job workflow. The server remains responsible for assignment authorization and request-state validation.

## Data and Access by Request State

| Request state | Driver mechanic contact | Driver external tracking link | Garage mechanic contact | Completed-record treatment |
|---|---|---|---|---|
| Accepted | Available after assignment | Not shown | Available after assignment | Not applicable |
| On the way | Available | **Track Mechanic** can open the provided link | Available | Not applicable |
| Arrived / In progress | Available | Not shown | Available | Not applicable |
| Work finished, awaiting Driver confirmation | Workflow-dependent | No Driver tracking action | Available in the assigned-job workflow | Not yet completed |
| Completed, payment pending | Under Done → details | **Not exposed** | Under Done → Show details | Name and phone retained |
| Completed, payment verified | Under Done → details | **Not exposed** | Under Done → Show details | Name and phone retained |

The status-based restrictions are applied through backend serializers and mobile presentation logic. Access is limited to authenticated participants with the corresponding request ownership or accepted-garage permissions. The external URL is not made available to unrelated users.

## Location Sharing: What the Integration Does

- The garage supplies a Google Maps location-sharing link, rather than uploading live GPS points to RoadAssist.
- RoadAssist validates the link format and supported Google Maps host and stores it with the assigned mechanic's record.
- The Driver can open the link through the device's external navigation/browser handling while the request status is **On the way**.
- Google Maps, not RoadAssist, displays any location movement and associated information made available by the sharing account.
- RoadAssist continues to display its own request statuses through foreground polling (approximately every 15 seconds in relevant screens). That polling concerns the **job state**, not the mechanic's geographic movement.

### Distinguishing Status Refresh from Live Location

| Feature | Source | How it updates |
|---|---|---|
| Request or job status | RoadAssist backend | Foreground periodic polling and relevant explicit interactions |
| Shared mechanic location | External Google Maps sharing link | Google Maps' own sharing service, subject to the sharer's settings and connectivity |

The prototype does not implement RoadAssist-hosted GPS telemetry, automatic ETA calculations from a mechanic's live position, continuous background location monitoring, or push notifications for these updates.

## Consent, Security and Privacy Considerations

**Garage-recorded consent.** The assignment form requires confirmation that the mechanic has agreed to share the contact information and link with the Driver. The confirmation is recorded through the garage workflow; RoadAssist does not independently authenticate the mechanic or verify that consent directly with Google.

**URL validation.** The backend restricts submitted links to supported Google Maps URL formats and hosts. A syntactically acceptable link is not proof of an active sharing session or accurate live location.

**Third-party disclosure.** Depending on the Google Maps sharing account and settings, opening the link may reveal a Google account's profile name, photograph, device battery information, or other details controlled by Google Maps. A garage should obtain a link from the intended mechanic's authorized sharing session rather than from an unrelated account.

**Workflow restrictions.** Mechanic details are visible to authorized participants; the Driver tracking action is offered during **On the way** only. The tracking URL is omitted from completed-job API representations on both sides. Completed records retain the mechanic's name and phone number for job history and possible follow-up.

**End of sharing.** Removing the RoadAssist tracking action after completion does not itself stop a sharing session in Google Maps. The individual controlling that Google Maps account must manage or end the external sharing session in Google Maps.

**Secrets and demonstration data.** Repository documentation and test fixtures should not include real mechanic contact details, private live-location sharing URLs, API secrets, or identifiable participant records.

## Limitations

1. RoadAssist cannot guarantee that the URL continues to represent an active location-sharing session.
2. It cannot independently verify the sharer's identity, consent, live position, or arrival time.
3. The link may expire, be revoked, become inaccessible, or depend on network availability and Google Maps permissions.
4. Foreground status refresh is not equivalent to real-time GPS tracking, and the application does not provide a push-notification channel for mechanic location updates.
5. The prototype uses garage-managed mechanic identity and contact information instead of a separately authenticated mechanic account.

A future production implementation could consider authenticated mechanic identities, direct mechanic consent controls, short-lived/expiring sharing permissions, and carefully permissioned location updates. These are **future enhancements**, not functions claimed as implemented in RoadAssist.

## Verification

The mechanic-assignment backend test module recorded **18 passing tests** in the local PostgreSQL testing environment. The full Django regression run reported **235 discovered tests, with 234 passed and 1 skipped**; the full Flutter regression run reported **1,658 passed** with clean static analysis (recorded 25 November 2026).

Relevant implementation and test locations include:

- `backend/service_requests/` — request model, serializers, assignment and state rules, and backend tests.
- `mobile/lib/screens/provider/provider_home_screen.dart` — Garage assignment form and job progress controls.
- `mobile/lib/screens/driver/my_requests_screen.dart` — Driver request details, mechanic contact, and external link action.
- `mobile/lib/services/` — network/API and external-action integration.
- `mobile/test/` — widget and workflow regression tests.

For the complete system context, see the [Application Implementation Overview](application_implementation_overview.md) and the repository [README](../README.md).

## User Acceptance Testing Feedback

Participants highlighted mechanic contact information, external live-location sharing, and the ability to assign mechanics to different jobs as useful features of RoadAssist.

Suggested improvements included estimated mechanic arrival times, push notifications, and a dedicated mechanic management feature to simplify job assignment.

These suggestions provide direction for future development and do not represent functionalities implemented in the current prototype.
