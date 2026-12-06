# App Store Connect questionnaires

The answers are the same for all three platforms.

## App Privacy ("nutrition label")

**Data collection: "Yes, we collect data from this app"** (since 2026-12-05: error reports,
`docs/diagnostics.md`). Choose these three types, all under **Diagnostics**:

| Data type | Linked to the user? | Used for tracking? | Purpose |
| --- | --- | --- | --- |
| Crash Data | No | No | App Functionality |
| Performance Data | No | No | App Functionality |
| Other Diagnostic Data | No | No | App Functionality |

The page then shows *Data Not Linked to You: Diagnostics*.

Why that's right:
- **Collected:** reports leave the device for the developer's CloudKit container, so they count,
  even though they can be turned off (Apple's "optional disclosure" exemption needs the user to
  start each sending, and these are automatic).
- **Types:** the error, its description and the app's log are *Other Diagnostic Data*; MetricKit
  crash payloads are *Crash Data*; hang, CPU and disk-write payloads are *Performance Data*.
- **Not linked:** reports carry no account, name, email, server, address or media title
  (`Redaction.scrub`), and no device or advertising identifier; the `session` field is random per
  launch. CloudKit stores the record's creator as a container-specific random ID for the iCloud
  account, from which the developer can't learn who it is; it's never matched with anything.
- **Not tracking, no other purposes:** used only to fix the app (App Functionality); not combined
  with other data, not shared, not used for analytics or ads.

Nothing else is collected: the only other hosts are plex.tv and the user's own servers, which the
user chose and signed in to. This matches `Apps/Shared/PrivacyInfo.xcprivacy` and `PRIVACY.md`.

If reports ever carry more (a user or device identifier, titles, settings), this answer, the
manifest and the policy change in the same release.

## Age rating

The questionnaire asks about the app's own content. Orpheum ships no content: everything it shows
comes from a server the user chose.

| Question | Answer |
| --- | --- |
| Violence, sexual content, nudity, profanity, horror, drugs, alcohol, tobacco, gambling, mature themes, medical | None |
| Contests, simulated gambling | No |
| Unrestricted web access | No (no browser; links open the system browser) |
| User-generated content, messaging or chat | No |
| Advertising | No |
| Parental controls | Yes: Plex Home managed users and PINs |
| Age assurance | No |

Expected result: the lowest rating (4+). If App Review asks for a higher one because the app can
play any video, accept it (17+/18+) rather than argue: it changes nothing else.

## Export compliance

Already answered in the build (`ITSAppUsesNonExemptEncryption = NO` on all three apps), so App Store
Connect won't ask per upload. Basis: the app's only encryption is standard HTTPS/TLS to Plex and to
media servers, through Apple's networking and, for some streams, the TLS in the bundled FFmpeg
(gnutls). Using standard encryption only for HTTPS is exempt from the export documentation. If
App Store Connect ever shows the question anyway, answer that the app uses standard encryption
only for HTTPS and qualifies for the exemption.

## Content rights

"Does your app contain, show, or access third-party content?" → **Yes.**
"Do you have all necessary rights?" → **Yes.** The app shows the user's own media, metadata and
artwork from the user's own Plex server and account; it ships none and offers none.

## Digital Services Act (EU)

Business > your account: declare trader status before the app can be offered in the EU.
- **Free app, no in-app purchases, not run as a business:** you can declare *not a trader*.
- **Paid:** you are a trader; your address, phone and email are **shown publicly** on the EU store
  page. A PO box or business address is fine, and worth having (the EULA already lists your home
  address; consider changing it to the same).

## Pricing and availability

- Price: **Free** (decided 2026-12-02).
- Availability: all countries, or leave out France if export compliance ever asks for French
  declaration documents (not expected with the exemption above).
- Mac: "Make this app available on Mac computers with Apple silicon" (the iPhone app on Mac) →
  **off**, since there's a real Mac app. Apple Vision Pro iPad/iPhone compatibility → off until
  tested.
