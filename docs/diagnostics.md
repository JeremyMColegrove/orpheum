# Diagnostics: error codes, the on-device history and reports to the developer

## What happens when something fails

1. **The user sees it if they caused it.** A native alert with a message from `UserMessage`, an
   error code ("Error code: P-NET") and, where it helps, Try Again. Failures in the background
   (sync, Top Shelf, progress reports) aren't shown; one that keeps happening is shown once per
   session (`ErrorReporter.recordRepeating`).
2. **It's recorded** (`ErrorReporter`): the unified log (subsystem `app.orpheum`) and a history of
   the last 200 on the device, shown in Settings › About › Recent Problems.
3. **It's reported** while Settings › About › Share diagnostics is on (the default):
   `DiagnosticsUploader` saves an `ErrorReport` record to the public database of the CloudKit
   container `iCloud.app.orpheum`, carrying the code, what the app was doing, the error's
   description, the app version, system, device model and the app's last ~300 log lines. A
   MetricKit crash or hang payload goes along as the `attachment` asset (iPhone and Mac; Apple TV
   has no MetricKit).

Everything in a report is scrubbed (`Redaction.scrub`): no URL queries (tokens), token/password/PIN
values, emails, host names, IP addresses or user folders. Log lines with `privacy: .private`
values arrive as `<private>`.

Limits: each problem (code + context) is reported once per launch, at most 25 reports a day.
"Offline" isn't reported. Unsent reports wait on the device (20 at most, for 14 days): offline, or
on a device not signed in to iCloud (a public database only takes records from a signed-in
account). Turning the setting off drops them.

## One-time setup (owner)

1. **Container** (Apple's steps: "Enabling CloudKit in Your App"). With your team in
   `Config/Local.xcconfig`, run `xcodegen generate`, open `Orpheum.xcodeproj`, select the
   **iOSApp** target › Signing & Capabilities. "Automatically manage signing" should be on (it is,
   from `Config/Shared.xcconfig`). The **iCloud** section is already there with CloudKit ticked,
   since the entitlements files in the repo ask for it: under Containers, click **+**, create
   **iCloud.app.orpheum**, and make sure its box is ticked. Then check the TVApp and MacApp targets
   show the same container ticked (one container, shared by all three apps). Xcode registers it
   with the App ID `app.orpheum` and updates the profiles.
   - The name can't be changed or deleted later. If Xcode offers a different name, stop: the
     build setting `ORPHEUM_DIAGNOSTICS_CONTAINER` and the entitlements must match it.
   - The entitlements name the container as `iCloud.$(BUNDLE_ID_PREFIX)`, filled in at build
     time. The Apple TV app has Push Notifications (`aps-environment`): tvOS refuses CloudKit without it,
     though the app uses no push. Xcode may add it to the others too; harmless. The project is generated, so anything changed in Xcode's UI other than the
     entitlements files is lost at the next `xcodegen generate`.
   - The device or Mac needs an iCloud account (separate from your developer account): Settings ›
     your name on iPhone, Settings › Users and Accounts on Apple TV, System Settings on the Mac.
   - Check it worked: https://icloud.developer.apple.com/ lists the container.
2. **Schema.** Run a Debug build on iPhone or Apple TV and make it fail once (for example, play
   something with the server stopped). CloudKit creates the `ErrorReport` record type and its
   fields in Development as the first report arrives. Only fields that report has are created:
   add **`attachment` (Asset)** by hand in Console › Schema › Record Types › `ErrorReport` if
   it's missing (most reports carry no crash payload), or Production will refuse reports that do.
3. **Permissions.** CloudKit Console › Schema › Security Roles, on `ErrorReport`: `_world`
   nothing; `_icloud` (any signed-in iCloud user) **Create** only, no Read, or any copy of the
   app could read everyone's reports; `_creator` Read and Write (their own records; harmless).
   The developer reads everything in the Console whatever the roles say; the app never reads.
4. **Indexes.** CloudKit Console › Schema › Indexes, on `ErrorReport`: `recordName` Queryable (to
   list records at all), `occurredAt` Queryable and Sortable, `code` Queryable.
5. **Deploy to Production** (Console › Deploy Schema Changes) before the release that ships this.
   Debug builds write to Development, App Store and TestFlight builds to Production.

All three apps, Debug and Release, have the iCloud entitlement, so every build needs a signing
team (`Config/Local.xcconfig`); an ad-hoc signed Mac build with it won't launch. Debug builds
report to the Development environment, App Store and TestFlight builds to Production.

## Reading reports

- **CloudKit Console** › Data › Public Database › `ErrorReport`, sorted by `occurredAt`.
- To hand reports to someone fixing them, copy a record's fields (`code`, `context`, `detail`,
  `appVersion`, `system`, `device`, `log`) and download its `attachment`, if any.
- Delete old reports from the Console from time to time: the privacy policy promises they're
  kept no longer than a year.
- Apple's own crash and hang reports still arrive in Xcode › Organizer from users who share
  analytics with developers; they're separate from these.

The `code` field says where to look: `M-` server and network (`MediaError`), `P-` playback engine,
`S-` session, `SUB-` subtitles, `PL-` playlists, `MU-` music, `DT-` detail page, `PH-` photo,
`DB-` library cache, `K` Keychain (OSStatus), `FS-` storage, `MX-DIAG` MetricKit, `BUG` an
`ErrorReporter.expected` failure, `X-<domain>-<code>` an error type `UserMessage` doesn't know yet
(add it).

## Keep in step

A change to what reports carry changes PRIVACY.md (and the copy in AppUI's Legal resources), the
privacy manifest (`Apps/Shared/PrivacyInfo.xcprivacy`) and the App Privacy answers
(`docs/app-store/questionnaires.md`), in the same release.
