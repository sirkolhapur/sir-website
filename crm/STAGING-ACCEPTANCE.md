# CRM staging acceptance record

Use synthetic accounts, leads and provider responses. Set **Pass**, **Fail** or **Blocked** for each row and record staging build, date, evidence and defect reference. Keep the draft PR until every required row passes.

| Workflow | Exercise | Result | Evidence or defect |
|---|---|---|---|
| Admin | Add twice with the same request. Archive and restore. Resolve a shared-mobile inbox message to the correct enquiry. Retrieve media as a download. | Pending | |
| Team Lead | Bulk assign two open leads. Confirm a stale concurrent request cannot overwrite a newer assignment. Reject an unavailable counsellor. | Pending | |
| Counsellor | Claim an eligible enquiry, preserve call, note and task drafts across reload, and confirm another account sees none of them. Deny access to another counsellor’s profile, media and assignments. | Pending | |
| Reception | Create and update an enquiry and record a follow-up. Check source-rule assignment and denial of direct reassignment. | Pending | |
| Management | Run and export a report. Deny record-level and mutation access. | Pending | |
| SAGE | Register siblings with the same mobile, replay registration, preserve an existing assignment, and gracefully handle an archived match. | Pending | |
| Enrolment | Confirm an admission and link the same existing student twice. Reject mismatched UID, mobile and duplicate student linkage. | Pending | |
| WhatsApp | Mock signed inbound and delivery events. Reject invalid signature and cross-account attachment requests. Confirm unknown send results are not marked delivered. | Pending | |
| Reminders | Run scheduler dry run first. Activate only with a mock destination, inspect cron and pg_net results and verify one generic notification per due or overdue event. Confirm cancelled tasks are excluded. | Pending | |
| GA4 | Capture the mocked outbound request. Inspect its allowlisted feature and verify there are no student identifiers, contact fields, URLs or search text. | Pending | |
| Mobile and desktop | Check fixed mobile tabs, tap targets, keyboard focus and the back action. Test Inbox, Tasks and call form on a narrow viewport. | Pending | |
