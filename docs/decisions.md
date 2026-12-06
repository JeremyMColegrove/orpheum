# Decisions

Short log of non-obvious choices. Newest last.

## M0

- **MPVKit pinned to `1.1.0-n9.0.2`, LGPL product.** We depend on the `MPVKit` product, not `MPVKit-GPL`. The GPL variant adds Samba support and would make the whole app GPL. The pin is exact because MPVKit ships prebuilt binaries per tag; upgrades should be deliberate.
- **GRDB pinned to `7.12.0`**, using the system SQLite. `LibraryStoreTests/SQLiteCapabilityTests` confirms the FTS5 trigram tokenizer is available before M2 builds on it.
- **The generated `.xcodeproj` is git-ignored.** `project.yml` is the source of truth and the thing reviewed in diffs; run `xcodegen generate` after pulling.
- **Signing lives in `Config/Shared.xcconfig`,** overridable by the git-ignored `Config/Local.xcconfig`. Target settings in `project.yml` deliberately set no signing keys, because target settings would override the xcconfig. Without a team, macOS builds are ad-hoc signed.
- **App sandbox on macOS** with only `network.client`. ATS allows local networking (`NSAllowsLocalNetworking`) because Plex servers on a LAN are often plain HTTP on an IP address; remote connections still need HTTPS.
- **PGS fixture is generated, not downloaded.** FFmpeg cannot encode PGS, so `scripts/gen_pgs.py` writes a minimal valid `.sup` stream (PCS/WDS/PDS/ODS/END segments, RLE bitmap of the text "PGS"), which FFmpeg muxes into MKV. No third-party sample, so no licence question.
- **Fixture audio is mono.** The clips exist to exercise codecs, containers and track switching; channel layouts in the UI come from Plex metadata, not from these files.
- **Boundary rules are linted** by `scripts/lint-boundaries.sh` (run by `test.sh`): Plex hosts/headers/paths only in PlexKit; AVKit/Libmpv only in PlaybackKit; GRDB only in LibraryStore; AppKit/UIKit in shared packages only under a `Platform/` directory and behind `#if os(...)`/`#if canImport(...)`; no unscrubbed tokens in `Fixtures/plex`. Dependency direction itself is enforced by the package manifests.
- **tvOS and iOS are build-only in `test.sh`** (`build-for-testing`, so test targets must compile too). Tests run on macOS. Running them in the tvOS Simulator needs a simulator runtime, which isn't installed yet.
- **M0 proves MPVKit playback headlessly.** `PlaybackKit`'s internal `MPVProbe` plays each fixture through libmpv with `vo=null`/`ao=null`/`untimed`, checking it reaches the end with the expected tracks and chapters. On-screen rendering (Metal layer) belongs to `MPVEngine` in M3.
- **PlaybackKit links system frameworks on MPVKit's behalf.** MPVKit 1.1.0's static libraries need CoreGraphics, CoreText, IOSurface, QuartzCore, and on iOS/tvOS also UIKit and OpenGLES, but its manifest does not link them there, so the iOS/tvOS link failed. PlaybackKit's `linkerSettings` adds them. This links them only; no shared source imports UIKit. Revisit when upgrading MPVKit.
- **`MPVProbe` sets `sub-auto=no`.** Otherwise mpv loads `sidecar.en.*` next to `sidecar.mp4` by itself. M3's `MPVEngine` must decide sidecar loading explicitly from Plex's stream list rather than from mpv's filename matching.

## Owner clarifications (2026-11-26)

These change the brief; later milestones follow them.

- **One Plex account, many servers.** Signing in once brings in every server the account can see (owned and shared). All of them are usable at the same time; there is no single "current server".
  - M1: `MediaBackend` splits into an account level (sign-in, the resource list) and a per-server client (libraries, items, playback). The Keychain stores the account token plus each server's `accessToken` from `/api/v2/resources`. Connection selection runs per server.
  - M2: every cached row is keyed by `(serverID, ratingKey)`, and sync runs per server.
- **Merged browsing, with a per-server view.** Home, rows and search combine all servers. The same title on several servers appears once, with several sources; it is matched on Plex's `guid` (e.g. `plex://movie/…`), and the match key must be verified against real responses in M1. The sidebar can still drill into one server's libraries. Picking a version/server at play time is part of the title page.
- **Sign-in uses the link code only** (PIN flow: show the code, the user enters it at plex.tv/link), the same on Mac and Apple TV. "SSO" here means Plex's own account login on another device; no embedded web sign-in.

## M1: sign-in (started 2026-11-26)

- **Sign-in first, so the token comes from our own code.** `PlexKit.PinSignIn` runs the link-code flow (create PIN, poll every 2 s, replace the code when it expires or disappears, tolerate brief network loss while polling, fetch the user). The Mac and TV apps use it through `AppCore.AppModel`.
- **`strong=false` PINs** (see plex-api-notes.md): short codes for plex.tv/link.
- **Keychain layout** (`AppCore.KeychainStore`, service `app.orpheum`): `plex.clientIdentifier` (generated once, kept on sign-out), `plex.accountToken`, `plex.user` (JSON, so the app opens signed in while offline). Items use `AfterFirstUnlockThisDeviceOnly`. On macOS this is the login keychain, which works with ad-hoc signing; the data-protection keychain would need a team ID. With ad-hoc signing every rebuild is a new app to the login keychain, which asks for the password once per item each time; a developer with a team signs the Mac app with Apple Development (`CODE_SIGN_IDENTITY[sdk=macosx*]` in `Config/Local.xcconfig`), so "Always Allow" lasts across rebuilds (2026-12-02).
- **On launch** the saved account is shown immediately, then re-checked with plex.tv: a 401 signs out; offline keeps the account.
- **Integration tests reuse the app's sign-in (owner request).** Tests can't read the app's Keychain item without a macOS permission prompt, and the prompt comes back after every rebuild. So **Debug** Mac builds also write `~/Library/Application Support/OrpheumDev/session.json` (token, client identifier, username; folder 0700, file 0600) on sign-in and on launch, and delete it on sign-out. `MacApp-Debug.entitlements` adds a sandbox exception for that folder only; Release uses `MacApp.entitlements` with no exceptions, and `DeveloperSession.liveDirectory` is nil outside `DEBUG && os(macOS)`. PlexKit's integration suite (`PlexIntegrationTests`, tag `integration`) runs whenever the file exists, and is skipped otherwise. `PLEX_TEST_TOKEN`/`PLEX_TEST_URL` in the environment override it. This replaces the brief's `.env`-only setup and an earlier `plex-dev` command-line tool, which was dropped.
- **Fixture scrubber** (PlexKit test support, used when `RECORD=1`) removes tokens, identifiers, names, emails, IP addresses (including the dashed form in plex.direct hostnames), plex.direct certificate hashes and geolocation. It uses stable placeholders so cross-references survive. It collects identifiers in a first pass, so one embedded in a URL is caught regardless of key order.
- **The boundary lint ignores comment lines,** so doc comments may mention plex.tv.

## M1: servers and library (2026-11-26)

- **Split API surface (multi-server decision):** `PlexAccountAPI` (plex.tv: PINs, user, `servers(token:)`), `ServerConnector` (chooses a connection per server), and `PlexServerAPI`, which conforms to the `MediaServerBackend` protocol (one server: libraries, paged items, detail, children, image/direct-play/subtitle URLs, timeline, watched). The brief's single `MediaBackend` was split this way so several servers can be used at once. Other modules depend on the protocol.
- **`ItemID` = (server machine identifier, ratingKey).** Rating keys are only unique within one server.
- **Connection choice:** probe all connections in parallel via `/identity` (3 s timeout), requiring the machine identifier to match. Return immediately on a working local connection; otherwise choose the lowest-latency remote, and relay last.
- **Shared servers use their own `accessToken`** from resources; the account token is only a fallback.
- **Lenient decoding:** every field optional; arrays decoded element by element (`Failable`), so one malformed item is skipped and the page still loads. The page offset advances by what the server returned, so a skipped item never causes an endless loop.
- **Units:** the models use seconds (`TimeInterval`) and `Date`; Plex's milliseconds and Unix seconds stay inside PlexKit.
- **Tokens in URLs:** image, direct-play and subtitle URLs carry `X-Plex-Token` in the query, because players and image loaders can't add headers. Requests made by PlexKit itself send the token as a header. Absolute (external) image URLs never get the token. None of these URLs are logged.
- **Progress tests are opt-in** (`PLEX_TEST_MUTATIONS=1`), because scrobbling leaves a play-history entry that unscrobbling doesn't remove.
- **Scrubber keeps catalogue IDs** (`imdb://`, `tmdb://`, `tvdb://`): they're public and M2 needs them for cross-server matching. It now also redacts file paths, `Location.path` and library UUIDs.
- **Chapter titles** are mapped from Plex's `tag` at the owner's request, although no file on the test server has named chapters.
- **Dynamic range is derived in PlexKit** (`MediaStream.dynamicRange`): Dolby Vision (with profile) takes precedence over HDR10+/HDR10/HLG (from `colorTrc`), otherwise SDR. `isAtmos` comes from the audio profile text. M2's HDR and audio filters and M3's engine selector use these rather than raw fields.
- **Remote-streaming refusal (owner: "guess")**: playback first does a one-byte pre-flight (`checkDirectPlay`). HTTP 403 on a remote or relay connection maps to `remoteStreamingNotAllowed`, which the app shows as a native alert ("Can't Stream Away from Home") explaining the Plex Pass / Remote Watch Pass requirement, with no retry button. Unverified; see plex-api-notes.md.
- **Error alerts**: `DesignSystem.AlertContent` plus `.errorAlert(_:retry:)` (a native SwiftUI alert, focus- and keyboard-friendly on both platforms); `AppCore` builds the content from typed errors (`AlertContent.forError`). `AppModel.alert` replaces the old string-only Keychain error.

## Backend-neutral core (2026-11-26, after the M1 review)

- **`MediaCore` package** holds the app's own vocabulary: the models (`MediaItem`, `Library`, `MediaServer`…), `MediaError`, `ClientInfo`, `LinkCode`/`SignInEvent`, `PlaybackSource`/`PlaybackProgress`, and the two backend protocols, `AccountProvider` (sign in, refresh, list servers, connect) and `MediaServerBackend` (one server). It depends on nothing. PlexKit maps Plex into it; LibraryStore and PlaybackKit depend on MediaCore only. Dependency direction is now `Apps → AppCore → (LibraryStore, PlaybackKit, DesignSystem, PlexKit) → MediaCore`.
- **PlexKit's public surface is just `PlexAccountProvider` and `BackendKind.plex`.** DTOs, `PlexServerAPI`, `ServerConnector`, PINs and users are internal (tests use `@testable`). AppCore imports PlexKit only in `Composition/LiveBackends.swift`; the lint enforces this, and that MediaCore's code never names a backend.
- **Model changes:** `ItemID.key` (was `ratingKey`); IDs of versions, parts and streams are `String`; images are opaque `ImageRef`s (`primaryImage`, `backdrop`, `grandparentImage`, `Person.image`, `Chapter.image`) rendered by `imageURL(for:width:height:)`; `parentID`/`grandparentID` are `ItemID`s; `releaseDate` is a `CalendarDate` (no time zone, never shifts a day); `criticRating`/`audienceRating` are 0–10; watch state is `playCount`/`resumePosition`/`lastPlayedAt`; `colorTransfer` (was `colorTrc`). Plex-only strings are gone (`videoResolution` "1080", `videoFrameRate` "24p", `audioProfile`): derive from width/height and stream fields. `dynamicRange` and `isAtmos` are stored and filled in by the backend (`DynamicRange.from(colorTransfer:dolbyVision:hdr10Plus:)` is shared); Plex's Atmos text parsing stays in PlexKit. Open enums (`ItemType`, `Marker.Kind`) encode as plain strings.
- **External IDs are typed and on every item:** `MediaItem.externalIDs: [ExternalID]` (provider + value), including Plex's own `plex://` agent ID (provider `plex`) first. Listings and children send `includeGuids=1` (verified) so imdb/tmdb/tvdb are present without the detail call. Legacy agent GUIDs are normalised; `local://` is dropped. M2 matches titles across servers, and later across backends, on any shared `ExternalID`.
- **`playbackSource(for:)` replaces `directPlayURL` + `checkDirectPlay`.** It runs the one-byte pre-flight and returns URL, headers and an optional play-session ID, which is the shape other backends need (Jellyfin's PlaybackInfo). `reportProgress(_:)` with `PlaybackProgress` (carries `playSessionID`) replaces `reportTimeline`.
- **Canonical fixtures:** `Fixtures/canonical/*.json` are MediaCore models (sorted keys, ISO 8601 dates) that each recorded Plex response must map to (`CanonicalMappingTests`; `RECORD_CANONICAL=1` regenerates). A new backend records the same titles and maps to the same files. `MediaCoreTestSupport` (test-only product) loads them, so LibraryStore and PlaybackKit tests never parse server JSON.
- **Account storage:** one Keychain item `account.session` (an `AccountSession` as JSON) replaces `plex.accountToken` + `plex.user`; the client identifier moved from `plex.clientIdentifier` to `clientIdentifier` (migrated, so Plex doesn't see a new device). The old session format is not migrated: sign in once again. Sign-out also deletes the old items.

## Review fixes (2026-11-26)

- **Launch re-check no longer resurrects a signed-out session.** `AppModel` keeps the current `AccountSession`; after `refresh` returns it acts only if that session is unchanged, so a sign-out (or a different sign-in) during the check wins, including a late 401 for the old token.
- **No plain-HTTP connections by default.** `/identity` is unauthenticated and the machine identifier isn't secret, so over HTTP a device at a server's LAN address could pass the probe and receive the token. `ServerConnector` skips `http://` connections unless `PlexAccountProvider(allowInsecureConnections: true)`; a user setting for it comes with M4's settings. HTTPS `*.plex.direct` connections (local ones included) are verified by certificate.
- **Faster connect with a dead local address:** after the first remote answer, other probes get 300 ms more (not the full 3 s timeout). A working local answer still wins immediately. Cancelling a connect throws `CancellationError`, not `serverUnreachable`.
- **The direct-play pre-flight reads only the status** (`URLSession.bytes`, then cancel).
- **Base paths are kept** in player, image and subtitle URLs (servers behind a reverse proxy at `https://host/plex`), using the same URL builder as requests.
- **401 from a media server is `serverAccessDenied`,** not `unauthorized`: one revoked share doesn't sign the account out. Its alert says the server no longer accepts the account; other servers keep working.
- **Smaller fixes:** Keychain writes update in place (no delete-then-add window); the developer-session folder is re-tightened to 0700 even if it existed; decoding errors offer no pointless retry; undecodable items in a page are logged with a count.

## M2: LibraryStore (2026-11-26)

- **The cache is one SQLite file (GRDB over the system SQLite), treated as disposable.** It can live in Caches, which tvOS may purge. `LibraryStore.open(at:)` recreates it when it is missing or damaged, or was written by a newer app version (unknown migrations). Plex stays the source of truth: a lost cache costs one full sync (about 1.3 s for the owner's 1,400 items). Settings and tokens never live in it.
- **Schema (`Schema.v1`):** `server` → `library` → `item` (unique by `(serverID, key)`), with `genre`/`itemGenre`, `person`/`credit` (actor/director/writer + character), per-server `collection`/`itemCollection`, `mediaVersion` (size, resolution class, codecs, channels, dynamic range, DV profile, Atmos), `externalID`, `syncState` and the FTS5 table `itemSearch`. Deletes cascade, and a trigger removes the search row. Each item also stores its whole `MediaItem` as JSON (`payload`), which is what queries return. Watch state is also kept in columns that override the payload, so `updateWatchState` doesn't rewrite it.
- **Sync per (library, item type):** movie libraries sync movies; show libraries sync shows, seasons and episodes; music syncs artists, albums and tracks; other library types (photos) are kept as libraries only. The first sync, and any sync more than 24 h after the last full one (`fullSyncInterval`), lists everything and deletes what is gone. Otherwise it is incremental: `updatedSince` = the **latest change time seen, from the server's own timestamps** (`updatedAt`, `lastPlayedAt`), so device clock skew can't lose changes. Afterwards the server's count (`itemCount`) is compared with the cache's; a difference means a deletion or a missed change and triggers a full listing. A deleted-and-added pair (same count) or watch state cleared on another device waits for the daily full sync. A failed sync leaves the previous state, so the next one retries. Two syncs of one server at once share one run.
- **MediaCore changes for M2:** `MediaServerBackend.itemCount(in:type:)`; `updatedSince` now means "metadata **or watch state** changed" (Plex: two listings, see plex-api-notes.md); `MediaVersion.dynamicRange` (nil = unknown) and `isAtmos`, so HDR and audio filters work from listings. `DynamicRange` is `Hashable`. Canonical fixtures were regenerated for the two new fields.
- **Search:** FTS5 `trigram` over title, original title, people (cast, characters, directors, writers) and summary. Text is **folded in Swift** (case, diacritics, width) before indexing and querying, because the system SQLite's trigram tokenizer has no `remove_diacritics`. Every word must match. Words of three or more characters go through the index; shorter ones (trigrams can't match them) must appear in a title or a name. Words are quoted, so FTS operators are literal. **Ranking:** exact title or sort title, then title prefix, then all words in the title, then original title, then people, then anything else (summary); bm25 (weights 10/8/4/1) within a tier, then sort title. So title matches always beat summary matches. Seasons are excluded unless asked for.
- **Filters (`LibraryFilter`):** servers, libraries, library type, item type, watched/unwatched/in progress (shows and seasons by leaf counts), year range, decade, genres (any), person (cast/director/writer by name), runtime, resolution, dynamic range, audio codec, Atmos, added date. Everything combines with search text. **Media conditions must hold for one version** (a DTS SD copy plus an HDR10 4K copy is not "HDR10 with DTS"), and shows and seasons match through their episodes. **Resolution comes from frame size, with width counting too** (3840×1606 is 4K): 8K ≥ 6000×3600, 4K ≥ 3200×1800, 1080p ≥ 1700×1000, 720p ≥ 1200×700, otherwise SD.
- **Cross-server matching:** `otherSources(of:)` finds items of the same type on other servers sharing any `ExternalID`, including Plex's own `plex://` GUID. M4's title page uses it for the version/server picker.
- **Benchmark:** 5,000 synthetic items. The slowest of 45 searches and filtered searches took about 9 ms (target: under 50 ms).
- **The live full-sync test is in AppCoreTests** (`LibrarySyncIntegrationTests`), the one place that may combine PlexKit and LibraryStore. Like PlexKit's integration tests, it reads the Debug app's developer session and is skipped without one. AppCore's test target now depends on PlexKit and LibraryStore directly. The lint still allows PlexKit only in AppCore's `Composition/` sources.

## Owner answers after M2 (2026-11-26)

- **Sync never blocks the UI.** The app shows the cache immediately and syncs in the background: at launch, when the app comes back to the foreground (if the last sync is more than a few minutes old), and every so often while it stays open. The daily full re-list stays. **A "Sync now" button** (sidebar or library menu on Mac, settings on tvOS) runs a full sync of every server (`forceFull`), so deletions and watch state cleared on another device show up at once. The UI shows that a sync is running and when the last one finished, and a failed sync leaves the cache as it was, with a non-blocking error. Built in M4 as an AppCore sync coordinator (all servers, one at a time per server; `LibrarySync` already joins duplicate requests).
- **HDR on multi-version items in listings** (every version of a matched item is marked): accepted.
- **Episode search scope is a UI decision, still open.** Likely: home search finds series, not their episodes; a series page can search its own episodes. `LibraryFilter.types` plus a parent filter cover both, so M4/M8 picks it.

## M3: subtitles never choose the engine (owner decision, 2026-11-26)

- **The engine is chosen from the file alone** (container, video codec and tag, dynamic range, audio). The selected subtitle is not an input, so turning subtitles on never moves a Dolby Vision/Atmos file off AVPlayer. This replaces the brief's "choose MPV whenever a sidecar subtitle is selected". The audience is video enthusiasts: native DV output and Atmos passthrough come first.
- **On AVPlayer, the app draws every subtitle itself** (one style for all, needed for M5's settings): sidecar SRT and WebVTT downloaded from the server, and embedded text tracks (mov_text/tx3g, WebVTT) read through `AVPlayerItemLegibleOutput` with native rendering suppressed. **Subtitles that would need MPV (PGS, VobSub/DVD, ASS/SSA) are not offered for AVPlayer files**: they're filtered out of the track list rather than shown as unavailable. Accepted cost: the overlay doesn't appear in picture-in-picture or AirPlay.
- **Files that need MPV anyway** (MKV, DTS, TrueHD, `hev1` HEVC…) play in MPV with all their subtitles, which MPV renders itself.

## M3: PlaybackKit (2026-11-27)

- **`PlayerAdapter` is main-actor bound** (both engines are driven from the UI's actor), with async `load`/`seek`/`selectSubtitleTrack`, an `events` stream for `PlaybackSession`, and polled state for the UI. Every wait has a deadline (`ResumeOnce`: load 30 s, seek 10 s, mpv commands 30 s), so a player that stops answering fails with a typed `PlaybackError` instead of hanging.
- **`EngineSelector`** (pure function): AVPlayer for MP4/MOV/M4V with one video stream that is 8-bit H.264, HEVC tagged `hvc1`/`dvh1` (HDR10, HDR10+, HLG, Dolby Vision 5 and 8) or AV1 on devices with hardware AV1, and audio AAC/AC3/EAC3/ALAC/**MP3** (added: AVPlayer plays it). Everything else, and anything unknown, goes to MPV. The subtitle is not an input. Choosing an audio track the current engine can't play (DTS on an AVPlayer file) **reopens the file in MPV at the same position**, because hiding a DTS-HD track would be worse for this audience.
- **AVPlayer subtitles are drawn by the app** (`currentSubtitle`, `drawsSubtitles == false`): sidecar SRT/WebVTT parsed by `SubtitleParser` (italic and bold kept, other tags dropped, positioning not applied yet; UTF-8/UTF-16 with BOM, then Foundation's encoding detection, then Windows-1252), embedded mov_text/tx3g/608 through `AVPlayerItemLegibleOutput` with native rendering suppressed. The offset works for both (embedded cues are requested early and scheduled). **AVFoundation adds options that aren't tracks** (verified on macOS 27): a "Forced" copy of every text track, and an on-device speech transcription ("English (US) Transcribed") even on files without subtitles. Both are filtered out. Real forced tracks are left to M5, using the backend's `forced` flag.
- **AVPlayer can't send request headers** (no public `AVURLAsset` API), so it refuses a `PlaybackSource` with headers. Plex puts the token in the URL.
- **No audio delay on AVPlayer** (`supportsAudioDelay == false`; AVPlayer has no API for it). MPV uses `audio-delay`.
- **`MPVEngine`:** one mpv instance per engine, `keep-open=yes` (seeking back from the end works without reloading), `hr-seek=yes`, no automatic subtitles or sidecars by file name, `hwdec=auto-safe`. Sidecars are added with `sub-add … auto`. Video goes to a `CAMetalLayer` through `vo=gpu-next` and `gpu-api=vulkan` (MoltenVK); with no layer it decodes without output (tests). **On-screen output is unverified until M4's player view.** mpv's wakeup callback must be a plain nonisolated function: written as a closure inside the main-actor engine it inherits main-actor isolation and traps when mpv calls it from its thread (found in testing).
- **`PlaybackSession`:**
  - **Version and audio:** it picks the version (default: the first) and the audio track: the preferred language, else the server's selected or default stream.
  - **Track mapping:** it maps backend streams to engine tracks by position (the n-th audio stream is the engine's n-th audio track; embedded subtitles likewise among the offered ones) and sidecars by stream ID.
  - **Resume:** from the saved position unless it's in the first 5 s or the last 5 %.
  - **Progress reports:** sent on play, pause, buffering, seek, end and stop, and every 10 s while playing. Failures are logged, never shown.
  - **Prompts:** skip prompts for intro, credits and commercial markers, withdrawn in the marker's last second. The next-up prompt starts at the final credits marker, or in the last 30 s without one; when there is a next episode it replaces "skip credits".
  - **Remembering choices:** `onTrackChoice` reports the user's choices for M5 to store.
- **New fixture:** `multi_track.mp4` (H.264, AAC + AC3, two mov_text subtitles), so AVPlayer's contract tests can switch tracks.

## Native engine is next (owner, 2026-11-27)

- **Video quality, stability and freedom from bugs are the product's selling point.** Most files are MKV, so Dolby Vision, HDR and passthrough must work from MKV. Plan: `docs/native-engine-plan.md` (FFmpeg demux, then Apple's sample-buffer renderers, libdovi for DV profile 7 → 8.1, the app draws all subtitles, MPV only as a fallback).
- **Milestone order:** M3 (done) → **native engine** (starts with the go/no-go spike) → M4. The background sync coordinator stays at the start of M4.
- **Owner's test hardware:** Apple TV 4K, a Dolby Vision TV, 5.1 surround without Atmos, a Mac (M4 Pro), an iPhone 18 Pro. Atmos passthrough can be implemented, but the owner can't confirm the Atmos objects themselves.

## Playback planner (2026-11-27)

- **Conversion happens in the app, not on the server** (owner): the server only direct-plays the file's bytes, because other users' servers are unknown hardware and Plex versions. Server transcoding is only the bandwidth fallback (M5). The native sample-buffer engine is preferred over remuxing to HLS for AVPlayer (HLS can't carry TrueHD/DTS losslessly). See playback-architecture.md.
- **New `PlaybackPlanner` package** (MediaCore only; the lint forbids other imports): `PlaybackPlanner.plan` turns facts + environment + preferences + track selection into a `PlaybackPlan`. It replaces `EngineSelector` and `SubtitlePolicy` (moved in, M3 rules unchanged with today's engines) and the session's own track picking. PlaybackKit re-exports it (`@_exported import`), so `EngineChoice` etc. need no extra import.
- **The best plan wins, not the first engine:** each playable engine gets a plan; best picture, then Atmos, then channels; ties by native → AVPlayer → MPV. Found by the "more capability is never worse" property test (SDR-base Dolby Vision on an HDR display).
- ~~HEVC level correction~~ (removed the same day): the spike's level-6.1 diagnosis was wrong; the real cause was an `hvcC` without parameter sets (see "Native engine core"). `MediaStream.level` stays, as information.
- **Defaults chosen without asking (owner may change):** profile 7 → 8.1 conversion with a note; audio track = choice, then the preferred language (its selected, default, then first track), then the file's selected/default/first, without quality scoring yet; subtitles: the preferred language's non-forced track first.
- **Session fallback:** an engine that fails to open (`cannotOpen`, `unsupported`, `engine`) is excluded and the session re-plans; network errors are thrown at once. The failed player is stopped.


## Owner answers after the planner (2026-11-27)

- **Profile 7: keep converting to 8.1 by default.** It is the best picture on Apple hardware for both FEL and MEL. MPV offers nothing better, since it can't output Dolby Vision. The "base layer" setting stays as a hidden escape hatch for a file whose conversion looks wrong; no "use MPV" option.
- **Lossless audio first** (TrueHD/DTS-HD decoded to PCM over an EAC3 Atmos track) is the confirmed default.
- **Minimum Apple TV: Apple TV 4K 3rd generation (2022, A15) and later.** That model is what is tested; older ones aren't. No Apple TV decodes AV1 in hardware, so AV1 on tvOS goes to MPV (software decoding), and Dolby Vision profile 10 with it.

## Native engine core (2026-11-27)

- **Built and passing the shared contract**; details and test list in native-engine-plan.md "Step 2". Plans reach engines on `PlayerSource.plan` (optional; engines have defaults), so the contract suite didn't change.
- **`hvcC` without parameter sets is rebuilt from the first packet's in-band VPS/SPS/PPS.** This, not the HEVC level, was why the Blocks P5 file failed. The level rewriting was removed from the planner and the engine.
- **Colour extensions are required** on the format description (VideoToolbox decodes HDR10 as BT.709 without them); taken from the stream's parameter sets first, then the container.
- **`NativeFeature`** in `DeviceCapabilities` lists what the native engine can do; the planner plans only those. Built so far: none of the optional features.
- **The native engine stays off in the app** until bitmap subtitles (step 5), so PGS isn't hidden on files MPV shows it for today.
- **FFmpeg logging is limited to errors** (it writes to stderr and could print URLs with tokens).
- **Test-code lesson:** an `NSWindow` made in code is released on `close()` unless `isReleasedWhenClosed = false`; that crashed the test process.

## Native engine audio (2026-11-27, step 3)

- **AC3/EAC3 are always handed to the system compressed** on the native engine (and AVPlayer), not only when the output is a receiver: the system bitstreams or decodes them, and its decoding keeps Atmos on spatial-audio headphones. The planner's `.passthrough` now means this; notes still say when the output can't keep Atmos. `NativeFeature.built = [.passthrough]`.
- **Track switches and audio-delay changes restart only the audio**, so the picture never stops; the restarted audio starts 0.4 s ahead while playing.
- **Audio session** configured by the native engine on iOS/tvOS (see native-engine-plan.md "Step 3").
- **Native engine still off in the app** (owner, 2026-11-27: keep it off until PGS subtitles).


## M4: macOS app (started 2026-11-27)

- **Order:** M4 started before native-engine steps 4–5 (owner, 2026-11-27). The app plays with AVPlayer and MPV (`PlaybackEnvironment.conservative`); the native engine stays off until bitmap subtitles.
- **`LibraryModel` (AppCore)** is the signed-in state: every server connects at once, the cache shows immediately (also offline), and each server syncs as it connects. Screens re-read the cache when `revision` changes. Server names are remembered in settings (no credentials), so the sidebar has names before the server list arrives. Servers no longer shared with the account are removed from the cache. Sign-out stops everything and erases the cache, so the next account never sees the last one's titles.
- **`SyncCoordinator`:** sync at connect (launch), on returning to the foreground when the last sync is over 5 minutes old, every 15 minutes while open, and "Sync Now" (⌘R, the sidebar's footer, Settings), which re-lists everything; a Sync Now during a running sync runs right after it. Failures keep the cache and show a warning on the server's sidebar header.
- **Remembering the last working connection: not done.** The connector's 300 ms grace after the first remote answer (review fixes) already stops a dead local address from costing its 3 s timeout, and a working local address wins at once, so remembering would save almost nothing. `MediaServerBackend.connectionKind` was added for the stats overlay.
- **Merged grids:** "Movies", "TV Shows", "Music" list every server's libraries; a title on several servers (same catalogue ID) shows once, and its page offers every copy in the version picker ("4K · Dolby Vision · Atmos · TrueHD 7.1 · MKV · 58 GB — Server"). Per-server libraries are listed under each server.
- **Search** (cache, as you type) finds movies, shows, artists and albums, not episodes (the open M2 question; a show's own page lists its episodes).
- **Title page freshness:** opening a page fetches the item from its server, so progress made in another Plex app shows at once (and is written to the cache).
- **After playback** the cache gets the new watch state straight away (≥ 90 % or ended = watched; otherwise the resume position), and an incremental sync of that server follows 3 s later to pick up the server's own view.
- **Video output:** `PlayerAdapter.videoLayer` (AVPlayerLayer, MPV's `CAMetalLayer`, the native display layer). The app hosts it in a plain `NSView` sized by `VideoLayout`; it never imports AVKit or an engine. MPV's layer ignores 1×1 drawable sizes (the swapchain fails on them).
- **Player keys:** space, ←/→ 10 s (⇧ 60 s), `s`/`a` cycle subtitles (off → each → off) and audio, `f` full screen, `i` stats, Return takes the skip or next-up button, **Esc leaves full screen first, then closes the player** (guessed: closing straight from full screen felt abrupt). Controls hide after 3 s of playing without mouse or key activity.
- **Quality picker shows only "Original"** for now: server transcoding is M5's bandwidth fallback (the brief's step-down) and its endpoints aren't verified yet.
- **Images:** `DesignSystem.ImagePipeline` (memory cache 256 MB of decoded bitmaps, 512 MB disk `URLCache` in Caches/Artwork, downsampled with ImageIO, one load per URL).
- **Settings window:** account and sign-out, Sync Now / Rebuild Library Cache, and "Allow insecure (HTTP) connections" (off; read at launch, so it takes effect on the next launch).
- **`SettingsStore`** protocol with a `UserDefaults` implementation (CloudKit later, M10).

## M4 manual-test fixes: MPV (2026-11-27)

- **MPV had no sound in the app.** We set `ao=auto`, but mpv has no output with that name, so it opened no audio device ("Audio output auto not found!"). `ao` is now left unset (mpv picks Core Audio/AudioUnit) and set only to `null` for muted tests. Covered by `AppCoreTests/MPVPlaybackIntegrationTests` (live, on-screen Metal layer, real audio device at volume 0).
- **mpv's warnings and errors go to the unified log** (category `PlaybackKit.MPV`) and to `MPVEngine.recentLog`; nothing from mpv was visible before.
- **`gpu-context=moltenvk` and `hwdec=videotoolbox`**, as in MPVKit's demos: `auto-safe` tried Vulkan video decoding first, which MoltenVK lacks.
- **Buffering:** the owner's connection to the server measured 3–11 Mbps (curl and mpv's `cache-speed`), less than many files (Dan in Real Life 10 Mbps; 4K remuxes 55–92 Mbps). That was the repeated loading/playing (each change sends a timeline report) and the black screens: a 70 Mbps remux often doesn't get its first frame within 15 s. mpv now reads up to 300 MiB / 10 min ahead and, when the cache runs dry, waits for 5 s of buffer (`cache-pause-wait=5`, was 1 s) so it stutters less often. The real fix for files bigger than the link is M5's transcoding fallback.
- **The spinner says why** when the engine reads slower than the file needs ("Connection 3.6 Mbps · this file needs 10.2 Mbps"). `PlayerAdapter` gained `networkSpeed` and `diagnostics` (default empty; MPV fills both). The stats overlay shows MPV's decoder, video and audio output, dropped frames, network speed and buffer, refreshed every second.
- **mpv log lines drop URL query strings** before logging (`MPVEngine.redactingQueries`): mpv quotes failed URLs, which carry the server token, and the lines are logged as public.
- **On-screen pixel tests:** `MPVPlaybackIntegrationTests.showsPixelsOnScreen` and `MPVSwiftUIHostingTests` (the app's SwiftUI hosting and the whole `PlaybackSession` path, against a read-only backend) check the pixels the window server shows, read with `CGWindowListCreateImage` (looked up at run time; a process may capture its own windows without permission). mpv's state alone said "configured" while the owner saw black. `MPV_CASE=<ratingKey>`, `MPV_START=<s>`, `MPV_LOG=v` narrow a run for diagnosis.
- **Owner's black screens, resolved:** Gifted/Crazy, Stupid, Love were fine after restarting the app (a stale build). Dolby's "Art" demo is nearly black for its first ~7 s, and at 68 Mbps it buffers on the owner's connection.
- **MPV's video layer has a fixed size** (`MPVEngine.makeVideoLayer`): the display's native pixels at contents scale 1. mpv's MoltenVK output reads the size once, when a video starts, and never follows changes, while MoltenVK rebuilds its images from the layer's bounds. So a layer handed to the view after loading rendered into 1×1 (Art: black throughout), and a resize (full screen) left mpv drawing at the old size into a different-sized image: the first frame right, then a crop. The layer's bounds, contents scale and drawable are now locked; `VideoLayout` fits it into the view with `position` + a scale transform (aspect-fit, black around). mpv always renders at full display resolution. Pixel-checked across a mid-play window reshape in `MPVSwiftUIHostingTests`.
- **Debug `d` key in the player** saves the window as the screen shows it, the stats and the engine's verbose log (Debug builds keep mpv at "v") to `~/Library/Application Support/OrpheumDev/player-diagnostics/<time>/`. That is how the 1×1 output was found.
- **Windowed playback takes the movie's shape** (owner, 2026-11-28): while the player is open and not full screen, the Mac window's content aspect ratio is locked to the picture's (`PlaybackSession.videoAspectRatio`: the video stream's width ÷ height, else the version's, else the backend's rounded aspect ratio). The window reshapes once when playback starts (keeps its width and top edge, shrinks to fit the screen), stays locked while resized, unlocks for full screen (bars there are expected), and keeps that size when the player closes, only unlocked (owner: snapping back was jarring). The minimum window size is 480×200 (was 900×560), so a short movie-shaped window isn't forced to grow once browsing resumes. MPV's fixed-size layer takes the movie's shape too (the largest rect of that shape in the display's pixels), so mpv draws no bars of its own; AVPlayerLayer fills a same-shaped window by itself.

## Native engine step 4: Dolby Vision profile 7 and HDR details (2026-11-28)

- **Order (owner, 2026-11-28):** after M4, native steps 4–5 come before M5.
- **Profile 7 → 8.1 is our own Swift port of libdovi's mode 2, checked byte-for-byte against libdovi** (which MPVKit already bundles) rather than libdovi itself: libdovi's `unimplemented!()` paths would abort the app through the C API. Unconvertible RPUs are dropped and counted, never passed to the decoder as profile 7. Details in native-engine-plan.md "Step 4".
- **Container HDR10 metadata** (mastering display, content light level) is put on the format description.
- **`PlayerAdapter.displayCriteria`** (tvOS) carries the plan's frame rate and dynamic range for the window's display manager; the tvOS app applies it in M6.
- The native engine is **still off in the app** until step 5 (bitmap subtitles).

## Native engine step 5: picture subtitles, native engine on (2026-11-28)

- **PGS/VobSub/DVB are images drawn by the app** at their own places on the video (step 5 details in native-engine-plan.md). With them built, **the native engine is the app's first engine**, as the owner asked (on once PGS works); AVPlayer and MPV remain the session's fallbacks.
- **`CapabilityProbe` (AppCore) replaces `.conservative` in the app:** a Mac with an HDR-capable display is planned as HDR10/HLG/Dolby Vision (the system maps it to the panel through EDR), so profile 7 is converted and profile 8 uses the Dolby Vision decoder on the Mac too. Audio stays planned as stereo PCM on the Mac.
- **Subtitle default (guessed, owner may change):** with picture subtitles offered, the planner's default subtitle is the first track in the preferred language in file order, so a file with an embedded English VobSub and an English SRT sidecar now defaults to the VobSub (the server "Movie" row in the decision table).
- **Accepted gap until libass:** ASS keeps plain text on the native engine and ASS sidecars aren't offered there.
- **Fix:** the tvOS app didn't build at the M4 commit (`wantsExtendedDynamicRangeContent` is macOS-only, in the debug diagnostics); now guarded.

## Native engine: decode with VideoToolbox, not in the display layer (2026-11-28)

- **Stutter on Dan in Real Life (owner):** the display layer, decoding our compressed samples itself, dropped ~1 frame in 5 whenever the Mac was otherwise idle, with every frame on time. QuickTime, Safari and Infuse were smooth. Bisected to the layer's own decoding (native-engine-plan.md "Decoding before the renderer"): **the engine now decodes with VideoToolbox (`VideoDecoder`) and gives the layer finished frames**, as Safari and Infuse do. 0 dropped frames idle on Dan (25 fps H.264) and GOAT (4K Dolby Vision).
- **Rejected (owner):** keeping the screen redrawing with an invisible 1×1 window. It hid the drops, but was a workaround for our own design.
- **Debug diagnostics kept** (owner): the `d` trace logs the renderer's own counts each second (frames, dropped, corrupt, sent directly to the display, frame delay) and clock stalls/jumps against the wall clock; the report lists the video's layer tree and the on-screen windows. **Debug autoplay** (`ORPHEUM_AUTOPLAY=<ratingKey>@<seconds>`, `…_FULLSCREEN=1`, `…_DETAIL=1`, `…_SECONDS=n`, `…_FULLSCREEN_AFTER=n`; Apps/MacApp/DebugAutoplay.swift) plays an item in the real app, saves the diagnostics and quits. It reports progress to the server like any playback.

## M5 step 1: player settings, remembered choices, auto-skip, autoplay (2026-11-28)

- **Subtitle modes** (`SubtitleMode` in MediaCore, applied by the planner): Never, Forced only, Automatically (**default**: full subtitles when the audio isn't in the subtitle language, forced ones when it is, or when the audio's language is unknown), Always. Subtitle language defaults to the system language; audio language to the file's default track. `PlaybackPreferences.subtitleMode` defaults to `.always`, so earlier planner behaviour and the goldens are unchanged. Forced is the backend's `forced` flag on the track; PGS's per-picture forced flag isn't used yet.
- **Remembered per series** (episodes, keyed by the show's `ItemID`, so per server): the audio language and the subtitle choice the user last made while watching. A subtitle turned off for a series becomes "Forced only" for its other episodes (foreign dialogue still shows) unless the setting is Never; a forced track picked becomes "Forced only". Global settings are never changed by a choice in the player.
- **Remembered per item, and by track (owner's M5 pass, 2026-11-28: "subtitles and audio choices are not remembered").** Only languages were remembered, and only per series, so a movie or a rewatched episode forgot everything, and the second of two tracks in one language (commentary, SDH) couldn't be told apart from the first. Every choice is now stored for the item (`playback.item.<id>`, movies too) and, for episodes, for the series, together with a `TrackHint` for each track: stream ID, language, title, codec, channels, forced. When playback starts, the item's own choice wins, else the series'; the hint finds the same stream by ID (same file), else the best match in its language (title first, then forced, codec, channels). A remembered subtitle the engine can't show falls back to the automatic choice; subtitles set to Never ignore it. Choices saved before hints still load (languages only). Not done: telling Plex the choice (the official apps set the part's selected streams); that would be a server write and an unverified endpoint.
- **Subtitle offset per item**, stored only when non-zero.
- **Auto-skip** (off by default): intros, and credits that aren't the final ones, each once; seeking back into a skipped marker plays it. "Intro skipped · Watch" shows for 5 s after a jump. The final credits are never auto-skipped (post-credits scenes; with a next episode the countdown handles them).
- **Next-up countdown** (autoplay on by default): 10 s of playback from the final credits marker (pausing pauses it), or the file's end without markers. Dismissing cancels it.
- **Subtitle style** (`SubtitleStyle`: size as a share of the picture height, white/yellow, outline/drop shadow/none, no/translucent/solid box). The app draws AVPlayer/native text this way; MPV gets the same as `sub-*` properties (all accepted by this libmpv: `MPVSubtitleStyleTests`). ASS keeps its own styles on MPV; picture subtitles are unchanged. Text is now sized to the picture, not fixed at 30 pt.
- **Settings window** has General and Playback tabs, with a live subtitle preview.

## M5 step 2: thumbnails, Plex Home, quality step-down (2026-11-28, all built; Plex endpoints UNVERIFIED)

- **Endpoint verification is pending:** this session's sandbox refused reading the Debug session file for ad-hoc requests, so the Plex shapes below come from community documentation, each marked UNVERIFIED in code and in plex-api-notes.md, with offline tests pinning what we send and parse.
- **Preview thumbnails:** `MediaPart.hasPreviewThumbnails` from Plex's `indexes="sd"`; the BIF from `/library/parts/{id}/indexes/sd` is parsed by `PlexKit.BIFParser` into MediaCore `PreviewThumbnails`, downloaded in the background after playback starts, and shown above the scrubber while hovering or dragging. None of the owner's recorded parts have them. Live check: `PLEX_PREVIEW_ITEM=<ratingKey>` runs `PreviewThumbnailIntegrationTests`.
- **Plex Home:** `AccountProvider.homeUsers` / `switchUser(to:pin:from:)` (`GET /api/v2/home/users`, `POST /api/v2/home/users/{uuid}/switch?pin=`; 401/403 with a PIN → `MediaError.wrongPIN`). `AppModel.switchUser` keeps the current user on any failure; on success it saves the new session, erases the library cache (other watch states and libraries) **before** opening the new library, and rebuilds. Mac: Account → Switch User… (⇧⌘U) and Settings → Switch User…, a sheet of members with avatars, a lock on protected ones, and a 4-digit PIN field. The current user is found by name (switch IDs and account IDs are different keys).
- **Quality step-down:** `StallDetector` (pure): a stall is buffering that starts while playing, outside 3 s after a seek, lasting over 2 s (counted at the end, or while still going on after 2.2 s); two within 60 s → the session **offers** (doesn't force) the highest lower step that fits 80 % of the measured speed, else the next step down. "Switch" / "Keep Original" card in the player. Ladder (MediaCore `StreamQuality`): Original, 20/12/8 Mbps 1080p, 4/2 Mbps 720p, 1 Mbps 480p, limited to steps below the file's bitrate; the player's Quality picker is live.
- **Conversion playback:** `MediaServerBackend.transcodedSource(TranscodeRequest)` / `stopTranscode`. Plex: decision call, then `start.m3u8` (HLS, H.264, `directStreamAudio=1`, client identity in the query since AVPlayer can't send headers). Always from 0 with the player seeking to the position, so player time stays file time. It plays in AVPlayer (MPV as fallback); the selected subtitle is **burned in** by the server (every subtitle track is offered then), and changing audio or subtitle asks the server for a new conversion. The previous conversion is stopped when replaced, on Original, and on stop. The stats overlay says "Converted by the server (8 Mbps · 1080p)". Server load only; no watch history beyond the usual timeline reports.
- **Pre-existing lint failure** (not from M5): `lint-boundaries.sh` flags `import AppKit` in `PlayerModel.swift` (the debug diagnostics, since the native-engine commit).

## Native engine: decoded audio is lossless and fully labelled (2026-11-28)
- Bug: Leviathan (3350) TrueHD 7.1 played silently. Its AC3 tracks 2 and 5 really are nearly empty (centre + faint right only; measured), so they are not a bug.
- Decoded PCM (TrueHD, DTS, FLAC, PCM…) keeps every channel the decoder produces, in the file's order, at its sample rate, as 32-bit float (exact for 24-bit sources). The sample-format conversion runs with "unspecified" layouts on both sides, so it can never remix.
- Each channel is described by its own `AudioChannelDescription` (not a channel bitmap), from FFmpeg's per-channel positions, so custom orders, heights, wides, 22.2 extras and ambisonics (ACN/SN3D) are labelled. Apple's 7.1 convention: sides are Ls/Rs and backs Rls/Rrs. Unknown positions stay as numbered discrete channels (kept, not placed).
- Buffer times follow a running sample clock; a container timestamp only resets it when it is more than 40 ms off (Matroska's 1 ms rounding vs TrueHD's 0.83 ms frames).
- Inherent losses: Atmos objects in TrueHD and DTS:X objects are not decoded (FFmpeg gives the 7.1 bed; Apple devices can't bitstream either). The system downmixes when the output has fewer channels. macOS resamples to the output device's rate (Audio MIDI Setup); the app does not switch device rates (open).
- Tests: PlaybackKitTests/AudioChannelLayoutTests (incl. Fixtures/media/audio_flac_7_1_96k.mkv, bit-exact, channel order by tone), live AppCoreTests/NativeAudioTracksIntegrationTests (every Leviathan track).

## M5 step 3: Auto quality and the native read-ahead cache (owner request, 2026-11-28)

- **Owner:** Quality gets an "Auto": lower the quality when the connection is under the file's bitrate or the buffer can't keep up, **switching early and seamlessly while playing** so no buffering happens, and go back up when bandwidth allows. **Auto is the default** (Settings → Playback → Auto quality; the player's picker has Auto, Original and the steps).
- **Native read-ahead cache first** (`Native/ReadAheadCache.swift`): the native engine demuxed only ~6 s ahead and read through libavformat's HTTP, too little lead for an early switch. Network files are now read through FFmpeg custom I/O from a ring file on disk (1 GB on the Mac, 512 MB elsewhere, in Caches/PlaybackCache, removed on close) that a URLSession fills with `Range` requests ahead of the reader: one contiguous window, paused when `capacity − ⅛` ahead, so seeks back within it are instant; a seek outside restarts with a new range; dropped connections reconnect 4 times. It measures the real download speed. `PlayerAdapter` gained `bufferedAhead` (native: demuxed + cached seconds by the file's bitrate; AVPlayer: loaded time ranges; MPV: `demuxer-cache-duration`) and every engine reports `networkSpeed` (AVPlayer: the access log's observed bitrate). `NativePipeline.usesReadAhead` turns it off for comparison. Tested over a fake ranged server, including a fixture played and seeked over HTTP.
- **`AutoQuality` (pure, tested):** each second, with the buffer B and speed S against what the stream needs R: it drains at `1 − S/R` s per s; when that would empty it within 90 s (5 samples in a row) or B < 8 s (urgent), step down to the highest rung needing ≤ 70 % of S. Up one rung when S ≥ 1.6 × the higher rung's need for 30 s, B ≥ 30 s, and 60 s since the last switch. A deep buffer rides out a slightly slow link (9.5 Mbps for a 10 Mbps file with 300 s buffered stays Original). In Auto a real stall steps down at once (outside Auto it still offers).
- **Seamless switch:** the next stream (server conversion in AVPlayer, or the original in its planned engine with the same tracks) opens **paused on a standby engine** at a point inside the buffer (now + min(15 s, B − 3), at least 4 s), its layer hosted under the playing one so its first frame is ready. When playback reaches that point (timer for the last second) the standby plays and the old engine stops; only the picture quality changes. If opening took too long it meets the stream 2 s ahead. A seek, a track change or a manual quality choice cancels it (and stops its conversion). With under ~5 s buffered the switch is immediate (a short wait).
- **Not yet measured live:** how long Plex takes to start a conversion (the 4 s minimum lead may be short), and the exact handover gap. Owner to judge on screen.

## M5 fix: "Couldn't Change Quality" (owner's manual test, 2026-11-28)

- **Cause:** Plex refused every conversion with HTTP 400: it has no client profile for "Streamarr" on "macOS". Fixed with `X-Plex-Client-Profile-Name=Generic` (found by probing variants against the owner's server; plex-api-notes.md). Unit tests only pinned what we sent, so they couldn't catch it; the live tests `PlexM5IntegrationTests` and AppCore `TranscodePlaybackIntegrationTests` (switch to 4 Mbps, play, seek, back to Original; `PLEX_TEST_TRANSCODE=1`) now cover the real path.
- **Also fixed:** the old stream was stopped before the conversion opened, so a failure stopped playback despite "Playback continues as before". It now plays until the new stream is ready. The alert names the reason (e.g. "HTTP 400"), and failures are logged at error level.
- **Faster opens:** the conversion starts at the playback position (`offset`) instead of 0:00, and the playing stream holds its read-ahead (`PlayerAdapter.holdReadAhead`) while the new one opens, so they don't compete for bandwidth. Auto's head start is now 10–20 s (a conversion opened in 2–7 s on a free link; the 4 s guess was too short).

## M5: Auto starts on the right quality (owner, 2026-11-28)

- **Owner:** a big title on a slow link spun for minutes and only then dropped quality. Auto must measure the connection *before* starting and start on a stream it carries; scrubbing keeps the quality; the next title uses the same measurement. **No separate "maximum quality" setting** (owner): Auto alone decides.
- **`NetworkEstimates` (AppCore, per server, kept across titles):** fed every 5 s by what the playing engine measures (native read-ahead cache and AVPlayer; not MPV, whose figure drops when its cache is full), averaged halfway with each new reading. Forgotten after 30 minutes, or when this device's network path changes (`NWPathMonitor`: Wi-Fi ↔ wired, VPN). With no estimate, a speed check before the first title: up to 2 s / 8 MB of the file itself.
- **Start quality** (`AutoQuality.startQuality`): the highest choice needing ≤ 75 % of the estimate, i.e. min(connection, title). An original of unknown bitrate starts as itself. The session opens that stream directly (the conversion at the resume point, with the plan's audio and subtitle burned in); if the server refuses, the original plays. Auto off: always the original.
- **Scrubbing keeps the quality:** Auto ignores the buffer for 10 s after any seek (it is empty by design then); the stall detector already ignored seeks.
- Live: a title started straight on a 2 Mbps conversion at 15:00 played in 5.3 s (`TranscodePlaybackIntegrationTests.startsStraightOnAConversion`).

## M5 follow-ups (owner's pass, 2026-11-28)

- **Subtitle order within a language** (owner): Blu-ray PGS first, then text (SRT, ASS, WebVTT, mov_text), then DVD/DVB pictures (VobSub is low resolution). File order otherwise (`PlaybackPlanner.preferredFirst`). Applies to the automatic choice only; a remembered or picked track wins.
- **Styled ASS on the native engine (libass, `NativeFeature.styledASS`).** MPVKit's static libass 0.17.5 (ISC licence). The demux thread feeds each embedded ASS/SSA stream's events to its own libass track (`ass_process_chunk`; ReadOrder drops events read again after a seek), with the file's attached fonts (Matroska attachments); sidecar .ass/.ssa files are downloaded and read whole. Fonts not attached come from the system through CoreText (default family Helvetica Neue, then CoreText's fallback by script). Rendering runs on its own queue at the playback clock (each 50 ms tick; one render at a time, the latest time wins), at the picture's on-screen size in pixels (`PlayerAdapter.setSubtitleCanvasSize`, from the Mac overlay), so text is sharp at any window size; storage size = the video's. libass's one-colour masks are drawn with CoreGraphics into a few pictures (masks within 8 px are grouped, so top and bottom lines don't make one screen-sized picture) and shown by the picture-subtitle overlay. A redraw happens only when libass reports a change. The app's subtitle style doesn't apply to ASS: it keeps its author's look. Mac only until the tvOS player draws pictures (M6); there, ASS stays with MPV. Animation steps at 20 per second (the tick); smoother only if typesetting looks steppy.
- **Output sample rate matches the track** (owner: for video and music alike; setting "Match the output sample rate", on by default). Before the engine opens, and on an audio change, the session asks `OutputSampleRateControl` for the decoded track's rate (`MediaStream.samplingRate`); bitstreamed AC3/EAC3 leaves the output alone. Rate choice (`SampleRateChoice`): the track's own if the device has it, else the same family (44.1 / 48 kHz multiples), lowest at or above (exact upsampling), else highest below; no family rate → leave it. macOS sets the default output device's nominal rate (Core Audio); tvOS/iOS the audio session's preferred rate (unverified until M6 on the Apple TV). The rate found is put back 4 s after playback ends (episode to episode: no needless switch, which makes receivers drop out), at once on quit, and on the old device when the output changes. The native decoder keeps the file's rate (it only converts the sample format), so nothing resamples once the device matches; MPV and AVPlayer output at the device's rate the same way.
- **Test fixes:** `aCancelledConversionLeavesTheOriginalReadingAhead` waited a fixed 20 ms for the switch to start (raced on a busy machine; now waits for it); `holdingStopsReadingAheadButNotReading` used an 8 MB cache whose 2 MB held read-past nearly covered the 3 MB test file (now the 4 MB minimum). AppKit diagnostics moved to `AppCore/Platform/DisplayDiagnostics.swift` (module-boundary lint).

## M5.5: shared UI redesign, first build (2026-11-28)

- **M5 signed off** by the owner (live Home-member, PIN-switch and BIF-thumbnail checks and the full `scripts/test.sh` run done on their side).
- **Mockups approved as drawn** (Streamarr M5.5 mockups canvas: design language, nine Apple TV screens, Mac home/detail, iPhone home/detail/player). Amber `#F2A516` is the only accent, on `#0B0C0F`. No Netflix branding or assets.
- **Where the screens live: a new `AppUI` package** (owner approved), depending on AppCore, DesignSystem, MediaCore and LibraryStore. Every screen is there: onboarding, setup, Home, browse, search, detail, player and its panel, settings, user switcher. The app targets keep only scenes, windows, menus and platform input (each app is about 20–50 lines). AppKit/UIKit only appear in `AppUI/Platform/` behind `#if os` (video layer host, Mac window aspect lock, full screen, pasteboard, Debug autoplay), as the boundary lint already required.
- **Tokens stay in DesignSystem**, which AppUI builds on (DesignSystem must not depend on AppCore). **Every colour is in one file, `DesignSystem/Theme/Palette.swift`** (owner: easy to adjust later). The lint fails on a colour written anywhere else (`Color(hex:/red:/white:)`, `Color.orange`, `.foregroundStyle(.red)`…). Data colours (a title's ambient colours from the server, the user's subtitle colour) go through `Palette.color(red:green:blue:)`.
- **One adaptive design:** `Metrics` (`.tv`, `.regular`, `.compact`) holds the type scale, margins, card sizes, radii, button sizes and focus scale from the mockups. `.adaptiveMetrics()` at each window's root picks it **from the width** (tvOS is always `.tv`: ten-foot viewing). Components read `@Environment(\.metrics)`: one implementation per component. Platform differences are limited to input and chrome: the bottom tab bar on iPhone, tabs across the top on TV and Mac, the remote's commands on tvOS, keys and pointer hover on the Mac.
- **Components (DesignSystem):** `ActionButtonStyle` (primary white, amber when focused; accent; secondary glass), `CircleIconButtonStyle`, `ChromeButtonStyle`, `TileButtonStyle` + `.cardFocusTarget()` (the artwork lifts ×1.1 with a white ring on TV; renamed from `CardButtonStyle`, which clashes with tvOS's own), `PosterCard`, `LandscapeCard`, `PersonCard`, `CardArtwork`, `Shelf`, `SectionTitle`, `BackdropView`, `AmbientBackground`, `TitleLogo` (the logo once loaded, the title until then), `MetadataLine`, `MediaBadge` (4K filled, the rest outlined), `RatingChip`, `PillTabBar`, `UnderlineTabBar`, `Avatar`, `LogoMark`/`Wordmark`, `StatusPanel`, `LoadingView`, `ProgressBar`, `StatusRow`, `QRCodeView` (CoreImage, all platforms), `PinDots`/`PinPad`, `Motion` timings.
- **Verified Plex data for the detail page** (live server, PMS 1.43.6, recorded in plex-api-notes.md style here): `Image[]` has `clearLogo` (transparent PNG; `/photo/:/transcode` keeps the alpha) in listings and detail for movies, shows, seasons and episodes. `Rating[]` has `imdb://image.rating` (audience), `rottentomatoes://image.rating.ripe|rotten` (critic) and `.upright|spilled` (audience), `themoviedb://image.rating`, all 0–10. `UltraBlurColors` has four hex corner colours. `tagline`. With `includeExtras=1`, `Extras.Metadata[]` are `type: clip` with a `subtype` (trailer, behindTheScenes, sceneOrSample…) and play like any item (their parts are server paths). With `includeReviews=1`, `Review[]` holds Rotten Tomatoes critics (author `tag`, `source`, `text`, `link`, fresh/rotten `image`), on movies only (none on the show checked). **No user comments.** Shown: ratings, reviews ("Critics" row), extras. MediaCore gained `logo`, `ambientColors`, `tagline`, `ratings`, `extraKind` (all optional, so cached rows from older versions still decode) and `MediaItemDetail.reviews`/`extras`. Canonical fixtures re-recorded.
- **Prefilled sign-in link (verified):** Plex's PIN QR (`/api/v2/pins/qr/{code}`) encodes `https://www.plex.tv/link/?pin={code}`. `LinkCode.prefilledURL` carries it. TV shows our own QR of it; Mac and iPhone open it in the browser.
- **Detail page (owner):** movies and episodes stack Cast, Directed/Written by, Trailers & Extras and Critics on every platform. Shows put the seasons, Extras and Cast & Crew in underlined tabs. Seasons start on the next one to watch.
- **Home rows from the cache only** (instant, works offline): Continue Watching (in progress, last played first), Up Next (`LibraryStore.upNext`: per show played in the last 60 days, the first unwatched, unstarted episode after the last one played, skipping specials and shows with an episode in progress), Recently Added Movies, New Episodes (shows by their newest episode). Hero: up to six unwatched new titles with a backdrop (those with a logo first), never one in Continue Watching. It crossfades every 9 s, pausing while its buttons have focus. Continue Watching and Up Next tiles play straight away; their pages are in the context menu.
- **Never a "who's watching" page:** the avatar at the top left (and Account → Switch User… on the Mac) opens the switcher. PIN users get a keypad: one row on TV, a phone keypad elsewhere, and typing on the Mac. The fourth digit submits.
- **Setup:** the logo shows for about 2 s on every launch (400 ms under Reduce Motion). The first launch (nothing cached) shows "Setting up your library…" with each server's state, then Home once something has synced. With no server reachable it explains why (unreachable, or remote streaming not allowed: `LibraryModel.problems`). "No libraries yet" covers a connected server with nothing to show.
- **Player:** custom chrome (title, a compact stats line, the scrub bar with chapter marks, thumbnails while scrubbing or hovering, "Ends at", time left). Skip Intro/Credits is a large button. The next-episode card has the still and a countdown bar. The panel (Info, Episodes, Audio & Subtitles, Quality) replaces the Mac's menus and popover. Apple TV: left/right skip 10 s while playing, or move a scrub head with the thumbnail while paused (click jumps there). Swipe down opens the panel; Back closes the panel, then the player. Skip and next-up prompts take focus as they appear. All the Mac keys are kept, plus ↓/↑ for the panel.
- **Mac window:** `.hiddenTitleBar` (artwork runs under the traffic lights; the top bar leaves room for them), default size 1440 × 900, Settings window with the same two forms. Per-library browsing moved from the sidebar to a library menu on the Movies/TV Shows pages. Server status moved to Settings → Servers, with a spinner in the top bar while syncing.
- **iOS app target `iOSApp`** (iPhone, iOS 18), built by `scripts/test.sh`. AppUI is built and tested by it too.

## M5.5 owner pass 1 fixes (2026-11-28)

- **Backdrops never size their container** (`BackdropView` is a `Color.clear` with the image overlaid and clipped). A fill-scaled image used to stretch the hero and detail header to its own shape. Detail headers use only landscape art (backdrop, or an episode's still); with none, the ambient colours show. A poster is never stretched across.
- **No system bar in any window or size** (owner): no Mac window toolbar, no iPhone navigation bar. Pushed pages draw one glass back button (`navigationBackButton()`): beside the traffic lights on the Mac (⌘[), top left on iPhone. Apple TV uses the remote. Swipe-back on iPhone may not work without the system bar; the button is the way back.
- **Liquid Glass, the system's** (owner, from Apple's "Adopting Liquid Glass" guidance): `.buttonStyle(.glass)` for buttons, `glassEffect` for non-button surfaces (stats pill, prompt cards, the panel), `GlassEffectContainer` around related buttons, no glass inside glass. Glass buttons keep the system's adaptive foreground (`.tint(nil)`, `.foregroundStyle(.primary)`): a fixed colour (our white, the app's amber) turns off the material's vibrancy and its response to the user's glass look, Reduce Transparency and Increase Contrast. The player has no card: the timeline sits on a soft shade, and each control is its own glass button. Before OS 26 the same places use the system material.
- **Player, pass 2 (owner):** the title row sits level with the traffic lights on the Mac. Controls are medium-sized (`ControlIcon`). The always-on stats pill is gone: stats show only from the info button or `i`. On Mac and iPhone, audio, subtitles and quality are **native menus** on glass buttons (the system draws them in glass), with sync in a small popover. The custom panel is now just Info and Episodes there; Apple TV keeps all four tabs (the TV's own swipe-down pattern), restyled as plain text tabs and checkmark rows with no borders and no amber. Root cause of the bordered rows and white buttons: the player root was focusable, so every child style saw `isFocused == true`. Keyboard and remote input now live on a sibling layer.
- **Alignment (owner):** every top row (tab bar, back button, the player's close button and title) starts at the screen margin, in line with the content below it. On the Mac it sits under the traffic lights (`PlatformActions.windowTopInset`), never beside them. Pushed pages start their header below the back button (`backButtonClearance`).
- **Timeline chapters:** chapters are gaps cut through the bar (not dark lines on it). The hover/scrub label names the chapter ("Opening · 12:04", or "Chapter 3 · 12:04" when the file's chapters have no names). "Ends at" is as bright as the timecodes.
- **Top bars hide on scroll (owner, replaces "fade to solid"):** the tab bar, and the back button and its strip on pushed pages, sit on a soft gradient over artwork at the top of a page and fade and slide out of sight once the page has scrolled more than 12 pt (`ScrollShade`, `.hidesWhenScrolled`); scrolling back to the top brings them back. Hidden, they take no clicks, and on Apple TV no focus; Mac keyboard shortcuts (⌘[) still work. iPhone's bottom tab bar is the system's and stays. On the Mac every top row (tab bar, back button, player title row) starts `PlatformActions.topRowInset` from the window's top edge, ignoring the strip the hidden toolbar still reserves, so they all sit at the same height. Pages report their main scroll view with `.reportsScrollOffset()`; any new scrolling page must add it.
- **Pages start below floating bars via `pageTopInset`** (environment): the tab root sets it to the tab bar's height, and a pushed page's back button sets it to `backButtonClearance`. Pages pad their own header by it and scroll under the bar. Safe-area padding didn't work here, because the Mac pages ignore the top safe area to measure from the window edge, which also discarded the padding.

## M5.5 owner pass 2: settings and profile menu (2026-11-29)

- **Settings look like the system's (owner):** plain grouped lists with native rows (toggles, pickers showing their value, labelled values) and one-line footers; no custom title bar or tab strip. Three categories: General (account, servers, library sync/rebuild, HTTP connections), Playback (Auto quality, audio language and sample-rate matching, skipping and autoplay), Subtitles (when, language, appearance with a live preview). Settings is always a page in the app, never a separate window (owner). The sections are shared; navigation follows each platform (owner, after reviewing a shared TV-style layout on the Mac): **Mac:** a sidebar of categories beside the selected category's list, like System Settings, with the category named in the back button's row. **Apple TV:** a category list, each opening its own page like the TV's Settings app: the title centred at the top, the list on the right (centred vertically when short), the category's large symbol on the left, or for Subtitles a live 16:9 preview of the chosen style. **iPhone and narrow Mac windows:** the category list, each page with a large title. On the Mac, Orpheum → Settings… (⌘,) opens the page on the current tab (`AppModel.showsSettings`). The Settings scene is gone. `project.yml` now declares a shared scheme for each app, since `xcodegen generate` had deleted the Xcode-made MacApp and TVApp schemes.
- **Profile menu (owner):** the top-left avatar is now a native menu (Switch User…, Settings…, Sign Out…), replacing the gear button. On iPhone it sits at the top right of Home. Focused, the avatar lifts and gets the white ring. The ring is drawn from the top bar's `@FocusState`, because the old ring sat outside the button and never saw its focus. Settings… opens the settings page.
- **Sign Out asks first,** then forgets the sign-in (Keychain), the servers and the library cache, and returns to the Plex sign-in. The Mac's Account → Sign Out menu command still signs out without asking.
- **Apple TV settings fixes (owner):** the list holds only rows that do something when pressed (no focusable info rows; text above the first focusable row can't be scrolled back to). General's account, server status and last sync show as text under the symbol instead. The left side has a fixed 640 pt share, so the list starts just left of centre. Focused rows aren't clipped at the sides (`scrollClipDisabled` with a mask that clips only top and bottom). The list appears already centred vertically. The app no longer forces white text on tvOS, so system rows turn their text dark on the white focused background.

## M5.5: scoped search and the top bar's sort/filter button (owner, 2026-11-29)

- **Search starts in the tab you're on.** Apple TV and Mac have no Search tab any more; a round glass search button sits at the right of the top bar. **Apple TV:** it pushes the system search screen (`.searchable`: the TV keyboard, dictation, typing from an iPhone) scoped to the tab, with `.searchScopes` (All · Movies · TV Shows · Music, only kinds the account has) to widen it. **Mac (owner, after trying an in-place field): the same search page as the TV,** opened as a layer over the tab rather than pushed, so the tab stays alive underneath (its scroll position too). ⌘F or the button opens it: the page fades (no scaling, so it comes back exactly as it was) while the search button's glass grows into a large field centred at the top (`matchedGeometryEffect`), focused on arrival; closing plays it backwards (a plain fade with Reduce Motion). The scopes are the same pills as the top bar's tabs (owner: not the segmented control). Results below; the field scrolls away with them. Escape clears the text, then closes; the back button and ⌘[ close too. (`.searchable` would need the window toolbar, which the app never shows.) Tabs aren't filtered in place; their grids use the sort and filter menu. **Results wait for a pause in typing** (350 ms, every platform; clearing is immediate) and settle in with a short animation. **Changing scope with text entered** keeps the old scope's results up until the new scope's are read for that text, then crossfades (`BrowseModel.isCurrent`); before, the new scope briefly showed its whole unfiltered list. **iPhone:** keeps a Search tab (`Tab(role: .search)`) with the same screen and the system search bar.
- **Results across every kind** (the All scope) are shelves per kind (Movies, TV Shows, Artists, Albums), ordered by each kind's best-ranked match, so the likeliest title is in the first row. One kind is a poster grid.
- **Sort and filter moved into one menu** at the very right of the top bar (owner: the header menus interrupted focus). It holds Library (when there are several), Sort By and direction ("Newest First", "A to Z"), Show (Everything / Unwatched / In Progress / Watched), Quality (4K, HDR, Dolby Vision, Atmos), Genre and Decade, and Reset. The icon fills while a filter is on. The page header has nothing focusable: title, count and a one-line summary of what's in force ("“nolan” · Unwatched · 4K · Year, Newest First"). Pushed pages (a person's titles) and iPhone, which have no top bar, keep the menu at the right of the header. Choices are kept per grid (and per search scope) while the app runs; the library choice per tab too.
- **Focus moves by position (owner):** the top bar no longer sends focus to the selected tab when it enters the bar. Up from a poster lands on whatever is above it (the avatar, a tab, search or the menu). Tabs still change only when pressed. A page's first focus (opening the app, changing tabs) is the selected tab (`defaultFocus`, Apple TV), not the avatar the focus engine picked by position.
- **Apple TV choice pages (owner):** the system's tvOS picker page came up blank (black) when pushed from a settings page, so settings with a list of values (`SettingsChoice`: audio/subtitle language, when subtitles show, subtitle size/colour/edge/background) open our own page: the same layout as the other settings pages with a checkmark list, focus starting on the current value. Choosing moves the checkmark and stays; Back returns. Appearance choices show the live subtitle preview on the left. Mac and iPhone keep native pickers fed from the same options. Settings categories and choices are pushed as shell routes (`Route.settingsCategory`, `.settingsChoice`), like every other page.

## M5.5: Apple TV player options and panel (owner, 2026-11-29)

- **Every choice is a menu on a glass button; the panel is for reading.** The Audio & Subtitles panel tab is gone (owner: too large, covered the film, closed randomly, slow, not Liquid Glass). Subtitles, Audio and Quality are round glass buttons above the timeline at the right, as in the TV app. With the controls showing, swipe up to reach them (the first swipe up shows the controls); each opens the system's compact glass menu beside it (inline picker, checkmark on the current choice), so the picture stays in view. Down or Back returns to the video; play/pause still works on the buttons.
- **Sync adjusts in place (owner: not worth a tab).** "Subtitle Timing…" in the Subtitles menu (and "Audio Delay…" in Audio, where the engine supports it) opens a small − value + control (and reset) to the left of the buttons, focus on +, so the subtitles can be watched moving while it's adjusted. Down or Back closes it, back to its menu's button.
- **Swipe-down panel: Info, and Episodes for a show**, under the system segmented control (it replaced our text tabs, whose focus platter spilled over the neighbouring tabs and whose text took the app's amber tint). The panel is as tall as its page (a `frame(maxHeight:)` had made it a fixed 640 pt slab).
- **Fixes:** the panel's up-press close handler sat on the whole panel, so any up press inside a page closed it; it now sits on the tabs only (or on the Info page for a film). The controls never auto-hide while the option buttons, a menu or the sync control have focus. A Skip or Next-up prompt only takes focus from the video. The time row is its own view, so the clock ticking no longer rebuilds the controls and menus. Prompts and text subtitles sit above the taller controls.

## M6: tvOS app, first pass (2026-11-29)

- **Audio route on Apple TV and iPhone** (`PlaybackKit/Audio/AudioRouteProbe`): `CapabilityProbe` used to tell the planner every device was stereo, so decoded TrueHD/DTS/FLAC were mixed down to 2.0 on the Apple TV. It now activates the audio session and reads the route's channel count (`maximumOutputNumberOfChannels`, at most 8). Over HDMI, AC3/EAC3 count as passthrough: tvOS bitstreams them when the TV/receiver takes Dolby and decodes them itself otherwise. No API says which before something plays (`AVAudioSession.renderingMode` is resolved per playing item), so the stats show what the system did ("System Audio": Dolby Atmos, Dolby Audio, Multichannel PCM, Stereo). Spatial headphones (not HDMI) render Atmos. The Mac stays stereo.
- **Picture subtitles and styled ASS on every platform:** the shared player has drawn `subtitlePictures` since M5.5, so `NativeFeature.built` (PGS, VobSub, DVB, libass) now applies on Apple TV and iPhone too; those files no longer go to MPV there. The libass canvas is the picture's size in pixels (4K on a 4K TV).
- **Now Playing** (`AppCore/Player/NowPlayingCenter`): title, show/episode line, poster, duration and position in Control Center, with play, pause, toggle, scrub and ±10 s commands (the Apple TV's Control Center remote, the iPhone remote, the Mac's media keys). The position goes with the rate, so the system advances it itself; it's re-sent only on a state change or more than 1.5 s of drift. One press can arrive as both the remote command and the app's press handler, so a toggle within 0.4 s of the last is ignored.
- **The screen stays on while a video plays or loads** (`ScreenAwake`: the idle timer on Apple TV/iPhone, a display-sleep activity on the Mac). Before this the Apple TV screen saver could start in the middle of a film, because the app draws video itself and no system player holds the screen on.
- **Background and interruptions:** when the app goes to the background (the TV button, another app), a playing video pauses, which reports the position. An audio interruption (Siri, a call) pauses. On iPhone, losing the output (headphones unplugged) pauses. Not on Apple TV: the HDMI route is rebuilt when the TV changes mode for Dolby Vision or a frame rate, which must not pause the film.
- **Remembered choices are capped** (`AppSettings.rememberedItemLimit` 400 items, `rememberedSeriesLimit` 200 series, least recently played forgotten first, with the item's subtitle offset). Apple TV keeps UserDefaults in a small, size-limited store, and a choice per title played used to grow forever.
- **Cache purges:** the library cache, artwork and read-ahead buffer were already in Caches (tvOS may purge it while the app isn't running). A purged library cache costs one full sync behind the "Setting up your library…" screen. Settings, the sign-in (Keychain) and the known servers aren't in Caches.
- **Top Shelf** (new `TVTopShelf` app extension, tvOS): when Orpheum is in the Home Screen's top row, the shelf shows Continue Watching and Up Next (up to 10 each, 16:9 artwork, progress bars). The app writes `TopShelfSnapshot` (MediaCore) and the artwork as JPEG files to the app group `group.<bundle prefix>` (`Library/Caches/TopShelf/`) every time Home's rows reload, then calls `topShelfContentDidChange()`. No server address or token is written there; the extension never talks to a server. Selecting a tile opens its page; Play plays it (`orpheum://item?…` / `orpheum://play?…`, `AppLink` in MediaCore, `AppModel.open(_:)`, handled by the shell once it's showing). Sign-out and a Home-user switch empty the shelf. Unverified until the owner's pass: that the Top Shelf loads `file://` artwork from the app group.
- **Signing:** the team ID that was only in the Xcode project (lost on every `xcodegen generate`) is now in the git-ignored `Config/Local.xcconfig`, with `CODE_SIGN_IDENTITY[sdk=appletvos*] = Apple Development`. The TV app and the extension both need the app group in the team's account (Xcode's automatic signing registers it).
- **Lint:** AVKit may be imported outside PlaybackKit only in `Platform/` files (the display manager for Match Content), never for its player UI.

## M6: sleep timer and the controls' hide delay (owner request, 2026-11-29)

- **Sleep timer** (`PlayerModel.SleepTimer`): a moon button in the player (Mac and iPhone: beside Audio and Subtitles; Apple TV: after Quality in the swipe-up row) opens a menu with Off, 15/30/45 minutes, 1 hour, 1 h 30 min, 2 hours, and End of Episode / End of Movie. The moon fills while a timer is set, and the menu's header gives the time it stops. It counts clock time (pausing doesn't stop it) and carries over when autoplay starts the next episode. In its last minute (for End of Episode: from the final credits or the last minute) a Sleep Timer card replaces the next-up card, with a countdown and Keep Watching, which turns the timer off; on Apple TV the card takes focus from the video, so one click keeps watching. When the timer ends the video pauses and the player closes, reporting the position as Back does. End of Episode stops autoplay: the player closes instead of starting the next episode.
- **Hide controls after** (Settings → Playback → Player): 2, 4 (default, as before), 8 or 15 seconds without input while a video plays. Paused, the controls still stay up (Apple TV behaviour); Back still hides them. Replaces `Motion.chromeIdle`.

## Playback architecture split (owner request, 2026-11-29)

Owner: organise the engine around a "brain" and a frame pipeline that upscaling, sharpening,
smoothing and ML stages can join later. Behaviour is unchanged; details in
docs/native-engine-plan.md ("Engine structure") and docs/playback-architecture.md §6.

- **Native engine:** `PlaybackCore` (transport state, seeks, buffering via the pure `BufferPolicy`,
  on `PlaybackClock`) is the brain; `NativeEngine` only translates `PlayerAdapter` calls.
  `NativePipeline` is five parts around one locked value (`PipelineState`). A newer seek now
  supersedes one still waiting (scrubbing).
- **Frame stages:** protocol `FrameStage` (Swift has no abstract classes; a protocol with default
  methods does the job) run by `FrameChain` after VideoToolbox decoding. A failing stage is left
  out, never fatal. The planner decides which run (`VideoPlan.processing`), never at the cost of
  Dolby Vision, with a note for each step left out. No real stage yet.
  **To verify on hardware before the first real stage on DV-adjacent files:** that a stage's output
  keeps HDR10 metadata on the TV (attachments propagated); Dolby Vision pictures are kept out of
  processing until then.
- **Session:** `MarkerPrompts` (skip/next-up/auto-skip/autoplay as a pure value returning actions),
  `SeekTracker` (stale time reports, seeks while opening or reopening), `ProgressReporter`, and
  `EngineAttempts`, the one engine-fallback loop (it was written three times: start, conversion,
  standby). Track selection stays in `PlaybackSession`: it needs the session's player, plan and
  reopen at every step, so a separate class would only be the session behind a protocol.
- **App:** `PlayerModel` hands Now Playing/interruptions (`SystemPlayback`), the sleep timer's clock,
  scrubber pictures and the diagnostics report to their own types; `PlayerScreen.swift` is split
  into one file per component (Chrome, TV rows, Scrubber, Prompts, Overlays).
- **Lint:** only `PlaybackClock` (and the launch warm-up) may use `AVSampleBufferRenderSynchronizer`.

## TV mode kept during a conversion (owner request, 2026-11-29)

- **Plex can't keep Dolby Vision in a conversion** (its transcoder drops the RPU; P7 comes out as
  the HDR10 base, P5 with wrong colours). An HEVC/HDR10 conversion needs Plex Pass, a hardware HEVC
  encoder and the experimental setting, has mixed reports, and would still switch the TV from Dolby
  Vision to HDR10. Our conversions stay H.264 SDR.
- **Instead the TV keeps its mode:** when a stream hands over to a conversion, the original's display
  criteria (Dolby Vision/HDR10, frame rate) stay requested while conversions play
  (`DisplayModeHold`, `PlaybackSession.displayCriteria`). tvOS shows the SDR picture inside that
  signal, so changing quality no longer blacks the TV out. Back on Original, its own criteria apply.
- **A title that starts on a conversion** (slow connection) asks for the original's mode at once,
  worked out from its plan and the server's stream facts without opening it
  (`DisplayCriteriaRequest.original`): Dolby Vision gets a `dvh1` format description with a
  `dvcC`/`dvvC` box for the file's profile and level (8.1 for a converted profile 7).
- **Sound lost going back to Original (owner):** the system flushes the native engine's audio
  renderer when the HDMI audio output changes (here, the conversion's Dolby bitstream ending as the
  original's audio starts), and the renderer then stays silent. The engine only logged it; it now
  re-seeks where it is (`SeekRequest.Reason.outputChanged`), a moment's hitch instead of no sound.
- **To verify on the owner's Apple TV:** no blackout Original → 4 Mbps → Original, sound after
  returning to Original, a slow-connection start in Dolby Vision mode, and the SDR picture looking
  right in Dolby Vision mode. If sound is still lost, the Debug engine log shows whether "audio
  renderer flushed by the system" appeared.

## Performance pass 1: the player's controls lag on Apple TV (owner report, 2026-11-29)

Owner: the controls are very laggy while a video plays on tvOS. Causes found by reading the code
(no Instruments run on hardware yet), and what changed:

- **Whole-player redraws.** The scrub position was `PlayerScreen` state, set up to 60 times a second
  by a swipe, a glide or a drag, and the screen passes closures to `PlayerChrome` and
  `TVTrackButtons`, which SwiftUI can't compare, so each change rebuilt the whole chrome (menus,
  glass) as well. It is now a small `@Observable` `ScrubPosition`; the screen reads only `isActive`
  (scrub started/ended), and only the views that show the position (`Scrubber`, `TVTimesRow`, the
  new `PositionText` for Mac/iPhone) read the time. Subtitles moved to their own `PlayerSubtitles`
  view: with libass a new picture can arrive 20 times a second, and it used to invalidate the screen.
  `showsSleepWarning` ("end of movie" timer) read the clock, so the prompts layer redrew 10 times a
  second for the whole film; the last-minute flag is now checked with the twice-a-second system poll.
- **Home kept drawing under the player.** `MainShell` was only `.disabled` behind the player: its hero
  crossfaded a full-screen backdrop every 9 s (and prefetched the next one) for the whole film.
  The shell now goes to opacity 0 once the player has faded in (still alive: Back returns to the
  same place), and the hero doesn't rotate while something plays.
- **MPV sent a time event per frame** (up to 60/s, each running the session's prompt and progress
  logic on the main actor and redrawing the timeline). It now sends one per 0.09 s of playback
  while playing, as the native engine does; paused/seek positions are always sent.
- **Timeline drawing.** The chapter gaps were cut with `.destinationOut` in a `compositingGroup`
  (an offscreen pass), redrawn every tick. Now one segmented path, filled twice (played part
  clipped).
- **Artwork.** Loads nobody waits for any more (posters scrolled away) are cancelled, so a fast
  scroll doesn't queue downloads ahead of what's on screen; prefetches really run at utility
  priority (a poster that needs one raises it); the cache key is a string, not a URL rebuilt in
  each view body.

- **Focus moves rebuilt the menus** (owner, after the first fixes: moving between Subtitles,
  Audio, Quality and Sleep, and opening their menus, still slow). Every focus move changes
  `PlayerScreen`'s focus state and restarted the idle timer through view state (`lastActivity`),
  so the screen redrew, and the closures and focus binding it hands down made SwiftUI rebuild the
  chrome and all four menus each time (a tvOS `Menu` re-makes its system menu), also while a menu
  was opening. Making `PlayerChrome`, `TVTrackButtons` and `PlayerPrompts` `.equatable()` was
  tried and **reverted**: it didn't make the menus faster, and the focused buttons lost the
  system's white look (it needs the chrome to update with focus). Kept: the idle timer is a plain
  object (`IdleTimer`), so input changes no view state unless the controls were hidden (this also
  stops a full redraw per mouse move on the Mac).
- **Scrubbing moves only the scrub head** (owner): the times row, time left, chapter and "Ends at"
  show the playing position; only the scrub head, its fill and the badge with the preview follow
  the finger until the click.
- **Suspect for the slow menu and the video starting by itself** (to confirm from the console):
  opening a system menu plays the UI sound; with Dolby bitstream or multichannel PCM on HDMI,
  tvOS may reconfigure the audio output to mix it, which flushes the renderer's audio, and the
  native engine then re-seeks where it is (`audioWasFlushed`, f85f9ad) and resumes. Look for
  "audio renderer flushed by the system" / "audio output configuration changed" in the log.

- **Still slow after that** (owner: the Quality menu took 5 s to open, choppy, closed slowly,
  then the video started playing by itself). Not explained by the code read so far, so:
  the native engine's video feed, audio feed and libass queues ran at `userInteractive`, the
  main thread's own priority, competing with focus and menu animations on Apple TV's CPU; they
  work ahead of the clock, so they now run at `userInitiated` (as the demux thread already did).
  And a Debug-only `HangMonitor` (AppCore/Player) logs "Main thread blocked N ms" to the console
  while the player is open, to tell a busy main thread from slow drawing on the next test.

- **First Instruments trace (Animation Hitches, Release, Apple TV 4K at 3840×2160, 2026-11-29):**
  no main-thread hang over 125 ms and only 7 short hitches (17–50 ms); the app used about one
  core while playing. With the controls up the system composited only 20–24 frames a second:
  the TV was in 24 Hz (Match Frame Rate), so every UI animation runs at 24 fps then (the system's
  behaviour, not ours). Frames had up to 23 offscreen passes. Removed the ones we add: subtitle
  outline (four `.shadow`s, on screen for the whole film) is now the text drawn eight times in
  black under itself; no shadows on the player's title, times, scrub knob, preview or sync
  labels (top shade 0.45 → 0.6, Mac bottom shade 0.55 → 0.65 instead). The drop-shadow subtitle
  edge keeps its blurred shadows (a user choice).

To check on hardware: controls, menus and swipes during 4K/DV playback on both engines; if anything
still lags, an Instruments run (SwiftUI + Time Profiler + Core Animation) on the Apple TV says
whether it's main-thread or GPU time.

## tvOS player fixes: chapter names, TV mode before playing, frozen times (2026-11-29)

Owner: (1) the timeline says "Chapter 1", "Chapter 2" instead of the chapter's name; (2) the TV
switches mode after the film has started, so the first seconds play into a black screen; (3)
sometimes the times (elapsed, remaining, "Ends at") stop while the film plays on.

- **Chapter names come from the file.** Plex lists a file's chapters without names (no `tag`,
  `chapterSource` "media" on every test-server file), so the scrubber fell back to "Chapter N".
  Every engine now reads the container's chapters (`PlayerAdapter.chapters`): native from
  libavformat's `AVChapter` "title", MPV from `chapter-list`, AVPlayer from the chapter track
  (a track tagged "und" matches no preferred language, verified on macOS 27, so the file's first
  chapter locale then). `PlaybackSession.fileChapters` keeps them (also while a conversion plays,
  which has none); `PlayerModel.chapters` is the server's chapters (times, pictures) named from the
  file by start time within 1.5 s, or in order when the counts agree (`ChapterNames`). Generic
  names ("Chapter 03", "Kapitel 2", a bare number, a timestamp) count as no name: the scrub label
  still says "Chapter N" for those, the times row shows nothing. Contract test
  `readsTheFilesChapterNames` (all three engines, `chapters.mkv`/`.mp4`).
- **The TV changes mode while the file opens, and the film waits for it.** The mode used to be
  asked for only once the player was `.ready` (after the engine had opened and started playing).
  Now every start asks for the mode the original file wants (`DisplayCriteriaRequest.original`,
  from the plan and the server's stream facts) before opening, via `DisplayModeHold.expect` (until
  now only for titles starting on a conversion); once open, the engine's own mode takes over (same
  mode, so no second switch; another one after an engine fallback). `PlayerModel.displayCriteria`
  is no longer gated on `.ready`. `DisplayCriteriaHost` reports the request and the display
  manager's `AVDisplayManagerModeSwitchStart/End` notifications to `DisplaySwitchGate` (AppCore),
  and `PlaybackSession.beforeFirstPlay` awaits `settled()` before the first `play()`: a fresh
  request gets 1 s to start a switch (none comes when the TV is already in that mode or Match
  Content is off), a switch is waited for up to 10 s, then 0.3 s for the TV to show the picture.
  Usually the 1 s has passed while the file opened, so a title that needs no switch doesn't wait.
- **Frozen times were a scrub that never ended.** The times and timeline show the scrub head while
  a scrub is active. On tvOS a pan's `.began` (any touch of the clickpad, a resting thumb) started a
  scrub at the current time, and while playing only a click or Back ended it, so the times froze
  there while the film played on (and the controls never hid). Now only a finger that moves
  scrubs, and while playing a scrub left alone for 5 s (no click, no swipe, glide finished) goes
  back to the playing position, as in the TV app. Paused, the head still waits for the click.

To check on the Apple TV: a DV and a 24p title start only once the TV has switched (no black
seconds, no missed opening); a title in the TV's current mode starts without delay; resting a
thumb on the remote or swiping without clicking while playing; chapter names on the owner's files.

## TV mode on the click (owner request, 2026-11-29)

Owner: Plex and Infuse switch the TV the moment a video is picked, so it loads while the TV
changes mode. Ours asked once the session had connected, probed the device (the TV's HDR modes
over HDMI, the audio route), checked the connection's speed and planned.

- **The mode is worked out from the title's server details alone** (`PlaybackSession.expectedDisplayMode`:
  the same plan `start` makes, default track choices) with the last measured device
  (`CapabilityProbe.quickEnvironment`: the last environment with Match Content read again, else the
  launch warm-up's HDR modes; no HDMI query), and `PlayerModel` asks for it at once.
- **From a title page that is on the click:** `LibraryModel` keeps the full details title pages and
  plays fetched lately (50). From Home (Continue Watching, Up Next) it is right after the one detail
  request, before the connection check's speed test, the device probe and the session.
- **One request:** the session takes that request over (`preparedDisplayMode`) when its plan's
  display criteria agree, and keeps it once the file opens while the plan stays the same, so the TV
  isn't asked twice (a repeat would also hold the first play in `DisplaySwitchGate` for a switch
  that never comes). Without a frame rate from the server, or after an engine fallback, the
  engine's own request follows.
- **To verify on the owner's Apple TV:** the TV starts switching on Play from a title page, and a
  Home tile switches within the detail request; the film starts once the TV has settled.

## Leaving the player fades (owner request, 2026-11-29)

Owner: Back went playing → a flash of Home → the TV black as it left Dolby Vision. Now
(`PlayerModel.close`): the picture pauses and fades to black (0.35 s, `isClosing`); on Apple TV the
display host then gives the TV its own mode back while the screen is black (`releasesDisplay`,
`DisplayCriteriaHost.giveBack`) and the player waits for the switch to end (`DisplaySwitchGate`,
600 ms for it to begin, as no switch may come); the session is stopped and reported meanwhile (not
before the fade: stopping blanks the layer at once). Then the black player fades out over Home
(0.5 s; it still fades in at 0.25 s). Mac and iPhone get the same fade without the wait. The
position reported is where Back was pressed (the player is paused first).
**To verify on the owner's Apple TV:** Back from a Dolby Vision film: fade to black, the TV's
switch hidden in the black, then Home fading in, with no flash of Home before it.

## M6 signed off (owner, 2026-11-29)

The owner marked M6 complete after the Apple TV passes: tvOS player lag solved, Top Shelf, Now
Playing, display-criteria matching (TV mode on the click, kept during conversions, given back on
leaving), audio route, cache-purge resilience. Not done in M6, carried to later work if wanted:
extra Siri Remote gestures beyond the player's current swipe/click/glide handling, and the app
icon and static Top Shelf image assets. Next milestone: M7 (Netflix-style home).

## M7: Netflix-style home rows, first pass (2026-11-29)

Owner: no TMDB (no API key; nothing beyond what Plex gives). Show collections, and more categories
picked intelligently, Netflix-style, without rows repeating the same few titles on a small server.

- **No TMDB artwork in M7** (owner). Home uses only what Plex provides (backdrops, clearLogo, UltraBlurColors).
- **`HomeRowPlanner`** (AppCore, pure) picks the rows below Continue Watching, Up Next, Recently
  Added Movies and New Episodes, from `LibraryStore.titleFacts()`: per movie/show its genres,
  collections, directors, first 5 cast, year, ratings, watch state, Dolby Vision/4K, read with a few
  small queries and no JSON decoding. Home then reads only the chosen titles (`items(ids:)`).
  Planning runs off the main thread.
- **Kinds of row:** Because You Watched (up to 3 titles played in the last 60 days; unwatched titles
  scored by shared collection 5, director 3, cast 1 each up to 3, genre 1.5 each, decade 0.5; 3 or
  more), collections (release order; ones the user has started first), genre blends with a name of
  their own (Crime Dramas, Romantic Comedies, Sci-Fi Thrillers…; a fixed table, a blend is offered
  for shows only where it has a TV name), single genres (Comedies, Action Movies, TV Dramas,
  Docuseries…), decades (1970s on, Classic Movies before), Directed by / Starring (4+ / 5+ titles),
  Critically Acclaimed (critic 8.5+ or audience 8+), New Releases (this year and last), In Dolby
  Vision, Watch It Again (finished over a month ago). Categories take turns in a fixed pattern.
- **Genres read through `GenreTaxonomy`** (owner: titles with similar genres belong in one row,
  e.g. a period piece and a historical film). Synonyms first: each tag becomes canonical genres
  (Sci-Fi / Science Fiction / TV's Sci-Fi & Fantasy → Science Fiction (+ Fantasy); Suspense →
  Thriller; Period Piece / Historical → History; Action & Adventure → Action + Adventure; TV Movie
  dropped); unknown tags stay as they are. Then families, broader rows over several genres:
  Historical & Period (History, War, Western), Sci-Fi & Fantasy, Action & Adventure, Thrillers &
  Mysteries, Family, True Stories (Documentary, Biography), Music & Musicals. A family gets a row
  only with at least 1.2× its biggest member genre's titles (else that genre's row says the same).
  Blends, Because You Watched and taste all use the canonical genres. Fixed tables, predictable.
  **Later (owner):** grouping by what a title is about, with on-device sentence embeddings
  (NaturalLanguage) over summaries, for period pieces tagged only Drama and for mood rows.
- **Only rows worth a row** (owner, 2026-11-29: plenty of genres when there are enough titles to
  fill them, never a mess of rows repeating the same movies): at least 6 titles (collections 3,
  directors 4, actors 5); not more than 70% of that type's titles; **at least 20% different from
  every row above** (owner's rule: at most 8 of its first 10 in the first 10 of any one row above,
  fixed rows included); **new faces first** (titles shown up front least often lead each row;
  collections keep release order); **no worn-out titles** (a row whose first 10 would be mostly
  titles already up front in 3 rows is left out). A row turned down stays down.
- **Rows scale with the library** (owner): one row per 8 distinct titles, no other cap, so 10 titles
  in 4 groupings get at most one row and 10,000 titles can show every grouping that passes the rules
  (1,250 rows planned in a 10,000-title test, 158 ms on the M4 Pro, off the main thread). Home
  reads the planned rows' titles 12 rows at a time as the last row comes into view
  (`HomeModel.loadMoreRows`); a reload keeps as many rows read as before.
- **More groupings** for big libraries: decade × genre (1980s Action Movies, Classic Westerns),
  decades for shows (1990s TV), countries (British Movies, Korean TV) and country × genre (Korean
  Thrillers, British TV Comedies; a table of country adjectives, else "Dramas from Peru"), studios
  and networks (From A24, From HBO), Under 90 Minutes, and Because You Watched for more recent
  titles (one per 400 titles, 3 to 10). Countries and studio are read from the payload JSON
  (`json_extract`), no schema change.
- **Leans to what the user watches** (genres and people of titles played in the last year) with a
  jitter that changes once a day (FNV hash of day + key; Swift's `Hasher` differs per launch): Home
  differs day to day but doesn't reshuffle while it's being used. Within a row: unwatched first, then
  rating with the same daily jitter.
- **Copies on two servers** count as one title (shared catalogue ID), with either copy's watch state.
- **Collections come from the items' `Collection` tags** already synced (no new Plex endpoint). Smart
  collections and collections Plex hides from Home are not told apart; to verify on the owner's server.
- **No Up Next row** (owner: unclear what it was). Each recently played show's next episode is in
  Continue Watching instead, as on Netflix, ordered by when the show was last played
  (`LibraryStore.upNextEntries`); the Top Shelf has the one Continue Watching section.
- **Music is not on Home** (owner, after trying the idea: Home is for watching; music gets its own
  home in the Music tab, laid out for music, with M9 so its rows can play). The planner's music
  rows stay, behind `includesMusic` (off for Home; albums are then left out of rows, the budget and
  collections), for that Music home. What they do when on:
- **Music rows** (planner, `includesMusic`): albums are titles for the planner too (`TitleFacts` reads album rows,
  with the artist's name). A music category takes its turn in the pattern (every 5 or 6 rows, never
  two music rows in a row): Recently Added Albums first, then album genres (Rock Albums,
  Soundtracks…), album decades (1990s Albums), More from an artist (4+ albums), all held to the same
  size, broadness and freshness rules. Music collections join the collections. Album rows use square
  covers (`Row.Style.square`); a cover opens the album's page (music plays from M9).
- **Not yet:** a See All page per row, the owner's visual pass on Apple TV with the real library.

## Quality chosen by hand restarts right there; only Auto switches in the background (owner, 2026-11-29)

- **Owner:** on Apple TV a quality picked by hand took 20–40 s to show, the old stream playing on meanwhile. A manual choice (Auto → 8 Mbps, 4 → 2 Mbps) must act like a seek: the video stops, its buffer is dropped, the spinner shows, and the new stream plays from there once it's ready. Switching in the background is for Auto alone, when the network calls for it.
- **Cause of the delay:** the by-hand switch opened the conversion where playback was, and by the time Plex had started it (5.8 s on the owner's server) the original had moved on; the new stream then *chased* it, each seek ahead waiting for the server to convert that far and each try aiming 1.5× further, then waited for the original to play up to where it landed.
- **By hand now** (`QualitySwitchHost.restart`, the same path as a subtitle change on a conversion): the playing stream pauses and stops reading ahead, the spinner shows, the new stream opens at that frame and plays (a viewer who paused stays paused). A seek meanwhile is where it starts. If it can't open, the old stream carries on from where it paused. Anything Auto prepared is dropped; Auto turns off.
- **Auto, at once** (urgent, or under ~13 s buffered): the new stream opens where playback will be when it's ready, the expected opening time + 1 s ahead (`OpenTimes`, learned from each opening, conversions and the original apart, starting at 6 s and 3 s), within the playing stream's buffer − 1 s; it takes over in step when playback gets there. Chasing the playing stream (`meetAhead`) stops starting new seeks after 3 s; a playing stream whose clock stops for 1 s is taken over where it stopped. Auto's seamless switch inside the buffer is unchanged.

## Auto quality climbs without a hitch, faster; slow conversions don't black the screen (owner, 2026-11-29)

- **Owner:** on Apple TV, Auto's switch up stuttered and flashed the spinner before carrying on at the higher quality. It must be one cut: frame N the old stream's, frame N + 1 the new one's, no spinner. Climbing also took too long.
- **Causes found and fixed:**
  - **Up to the original, the native engine re-seeked** when the HDMI audio format changed (`AVSampleBufferAudioRendererWasFlushedAutomatically`): the picture froze and buffered. It now restarts the audio alone (`restartAudio`, as a track change does); the full re-seek is kept only if no audio has arrived 1 s later.
  - **The new stream took over short of buffer.** AVPlayer ignored `holdReadAhead`, so the old stream kept downloading; it now drops its forward buffer to 5 s while held. A paused standby loads 20 s ahead, and must have 4 s past the point before it may take over (`handoverBuffer`), else the switch is dropped and Auto tries later.
  - **The new stream was started on its own and nudged into step.** 89 ms off seen on Apple TV, more than the nudge closes in 2.5 s, and the old code then swapped anyway: a visible jump. Both engines now start at a host time computed from the old stream's clock (`play(atHostTime:)`: AVPlayer's `setRate(_:time:atHostTime:)`, with stall avoidance off for 3 s; the synchronizer's on the native engine). The nudge only trims the last milliseconds, measuring both clocks for the same host time (`mediaTime(atHostTime:)`) and aiming 0–4 ms ahead. A stream that doesn't start, or doesn't get in step, is given up rather than installed.
  - **The cut is on a frame boundary.** The player view's display link (`DisplayCutter`) runs the switch inside the refresh where the old stream moves to its next frame and the new one is on that frame (`FrameCut`), and the layers swap in that same transaction. The new layer is no longer moved to the top (out of the tree and back); the old one above it is removed.
- **Climbing sooner:** settle after a switch 20 → 10 s, speed held 10 → 5 s, buffer needed 15 → 13 s. 13 s is the floor: a seamless switch opens the new stream at least 10 s ahead (Plex takes ~6 s to start a conversion) plus 3 s for the handover; with less a climb would switch at once.
- **One stall is enough in Auto on a slow connection:** a stall over 2 s with the measured speed below what the stream needs (or unknown) steps down at once, also when Auto is turned on mid-stall (its samples only judge a playing stream, so a dry stream stayed stuck). A stall with speed to spare still waits for a second.
- **Black screen at 20 Mbps:** Plex was converting (H.264 and EAC3 7.1, logged as "Conversion video at …"), but took over 30 s to deliver the first segment; AVPlayer timed out and the session tried MPV, which waited on the same server with nothing on screen. A conversion that times out opening now tries no other engine: by hand the current stream carries on, and Auto leaves that quality alone for 5 minutes.
- **Limits:** if the two streams need different HDMI audio formats, the receiver may re-lock its sound for a moment; the picture no longer hitches. MPV can't start at a host time or tell its media time: switches involving it cut at once. **To verify on the owner's Apple TV:** the stats overlay's "Last Switch" (e.g. "frame 21134 → 21135, +1.5 ms") and the `PlaybackKit.Quality` log for each climb.

## M7 signed off (owner, 2026-11-29)

The owner marked M7 complete after their pass on Apple TV with their own library: Home rows
from `HomeRowPlanner`, collections, genre families and blends, Because You Watched, rows that
scale with the library, and the Auto quality work from the same day. Not done in M7, carried to
later work if wanted: a See All page per row, and embedding-based "what it's about" rows. Next
milestone: M8 (search and organizing UI).

## M8: search at scale (owner, 2026-11-29)

Owner: M8 is search performance and bugs, for someone with 10,000 movies and shows; no saved
smart rows and no collections written to Plex yet. All shows fixed shelves.

- **Measured first** (`SearchScaleTests`, opt-in: `SEARCH_SCALE=1 swift test --package-path
  Packages/LibraryStore --filter SearchScaleTests`): 7,000 movies, 3,000 shows with 90,000
  episodes, English-like summaries, on disk as in the app (DatabasePool, WAL). What one search
  read before, on the M4 Pro: 80 ms for one or two letters, 145 ms for a common word ("the"),
  50–75 ms for a name or a word. The Apple TV's A15 is roughly 2–3× slower.
- **Why:** episodes and seasons were 90% of the search index and every search matched and then
  dropped them; the count and the page each searched the index (two passes); the scope's genres
  were re-read on every keystroke; the ranking sorted whole rows (JSON payload included) for every
  match; and an open search page with an empty field read 120 items anyway.
- **Search covers titles only** (`SearchText.indexedTypes`: movies, shows, artists, albums,
  tracks). Migration `v2-search-titles` deletes episode and season rows from `itemSearch` and
  optimizes it; the writer no longer indexes them. A show's page lists its episodes; episode
  search, if wanted later, needs those rows back (a re-index from the payloads).
- **One pass per search:** `LibraryStore.page(matching:)` returns the page and `COUNT(*) OVER ()`
  together. The sort keys (the tier `CASE` and `bm25`) are computed a level down, since FTS5's
  `bm25` can't be called in a query with a window function, and only IDs are sorted; payloads
  are read for the rows kept.
- **All: the best 30 of each kind** in one query (`pagePerType`, `ROW_NUMBER() OVER (PARTITION
  BY type …)`), so a large music library's tracks can't push the movies out of the first page.
  No pages in All; a single kind (Movies, TV Shows, Music) is a grid with pages as before.
- **Fixed shelf order in All** (owner): Movies, TV Shows, Artists, Albums, Tracks; empty kinds
  hidden. Before, shelves were ordered by each kind's best match and moved while typing.
- **Tracks are searched** (All and Music). A track's tile is square, captioned with its artist,
  and opens its album until music plays (M9). It shows the artist's picture when it has none of
  its own; **to verify on the owner's server:** whether track listings carry `thumb`.
- **Typing (owner):** from three characters results follow a 350 ms pause; one or two characters
  wait 1.5 s (they match most of a library and are usually on the way to more), so short titles
  like *Up* still come up. Enter (TV keyboard, iPhone, Mac field) searches at once. `SearchPause`.
- **Genres** are read once per scope and again when the cache changes, not on every keystroke.
- **Fixed:** a scope picked during the typing pause got the old text (the pause's task wrote the
  text to the scopes as they were when typing started). The owner's report of the text resetting
  on All → Movies couldn't be reproduced; this was the only path found that loses it.
- **After**, same library and machine, 3+ characters: All 2–6 ms for a name or a specific word,
  34–42 ms for a name on half the library, 60 ms for "the" (ranking 10,000 matches: about 18 ms
  for the tiers, 14 ms for `bm25`; kept, since dropping `bm25` would worsen every ordinary search
  to save time on a word that is passed through while typing). One kind (Movies): at most 38 ms.

## M9 step 1: music plays, gapless (2026-11-30)

Owner: start M9, the music side. Step 1 is playback itself; the Music home (`HomeRowPlanner`
with `includesMusic`, Recently Played, round artists) and playlists follow as steps 2 and 3.

- **Its own engine, not the video stack** (`PlaybackKit/Music`). `PlayerAdapter`,
  `PlaybackSession` and the quality switcher are built around one file with a picture; music
  needs a queue and a seamless join between files. `MusicEngine` reuses the native engine's
  FFmpeg pieces (`Demuxer`, `AudioDecoder`: every codec, lossless float PCM, every channel, the
  file's own rate) and `PlaybackClock`, with one `AVSampleBufferAudioRenderer`. AVQueuePlayer was
  not chosen: no FLAC/Opus/ALAC-in-MKV guarantee, and its gapless depends on the format's metadata.
- **Gapless by construction.** FFmpeg drops encoder delay and padding itself (MP3 LAME/Xing,
  AAC edit lists, Opus pre-skip), so a file decodes to exactly its own samples. `MusicPipeline`
  re-stamps every buffer from a running sample count (`origin + samples ÷ rate`, timestamps in
  1/28,224,000 s so every common rate is exact) instead of the file's timestamps, so the next
  song's first sample sits where the last one's final sample ends. **Tested:** one 441 Hz sine
  cut at sample 60,417 (inside a codec frame) into FLAC, MP3 and AAC halves
  (`make-fixtures.sh`); each half decodes to its exact length, and played back to back through
  the engine the FLAC halves give the original wave sample for sample across the join
  (error < 1e-4); MP3/AAC are in phase (< 0.016; one sample off would be ≥ 0.034). Their edges
  carry the codec's own artefacts, up to 0.1, identical in FFmpeg's standalone decode.
- **The next song is opened ahead** (`openQueue`) as soon as the queue says what follows, so the
  join waits for no network. Network files go through a `ReadAheadCache` (96 MB window per song).
- **Queue changes after the next song is already in the renderer:** its audio is dropped with
  `flush(fromSourceTime:)` and the new next follows on at the same sample. If the renderer
  refuses (too close to the clock), the engine cuts over at the boundary instead (one gap,
  only for a change in a song's last moment).
- **Measured:** `AVSampleBufferAudioRenderer` takes only ~1.2 s ahead and asks for more in bursts,
  letting its queue run low in between. So "buffering" (the clock waits) means the feed is stuck
  in a read (the network) *and* under 0.12 s is fed ahead, never a low queue alone; the feed also
  moves to the next song (or notes the end) without waiting for the renderer to ask. Decoded audio
  kept ahead: at most 2.5 s; the disk cache holds the rest.
- **Output sample rate follows each song** (the owner's rule for video and music): matched when
  a song starts with a rate different from the last; between songs of one rate nothing changes,
  so the join stays gapless. Restored 4 s after playback ends, as for video.
- **`MusicQueue`** (AppCore, pure, tested): entries have their own IDs (a song can be in twice);
  shuffle reorders only what's still to come and turning it off brings the original order back;
  repeat one/all decide what follows a song that ends on its own; Next pressed ignores repeat
  one; Previous restarts the song after 3 s, else goes back. Play Next, Add to Queue, remove,
  reorder (model only for now), clear.
- **`MusicPlayer`** (`library.music`) owns the queue and engine, lives as long as the library,
  and is independent of the video player: music keeps playing while browsing. Starting a video
  pauses music and hands it Now Playing; closing the video gives it back (paused). The server
  hears `/:/timeline` for the song playing (playing / paused / every 10 s / stopped), and a song
  that plays to its end is reported stopped at its full length (how video counts as watched).
  **To verify on the owner's server:** that this marks tracks played (play count, last played),
  which the Music home's Recently Played will need.
- **Now Playing for music:** title, artist (a compilation song's own artist from
  `originalTitle`), album, cover, queue position; next/previous track instead of ±10 s; shuffle
  and repeat from Control Center and the remote. Interruptions pause, and resume when the system
  says to. Unlike video, music never holds the screen awake. iPhone and Apple TV play on in the
  background (`UIBackgroundModes` audio; audio session `.playback` with `.longFormAudio` on iPhone).
- **UI:** album pages list songs disc by disc (choosing one plays the album from there; the
  playing song shows a speaker), Play / Shuffle / More (Play Next, Add to Queue) on albums and
  artists (an artist plays album by album, oldest first). A song's tile (search, rows) plays it
  on its own, with Go to Album in its menu; album and artist tiles have Play / Shuffle / Play
  Next / Add to Queue in theirs. The mini player sits above the tab bar on iPhone and along the
  bottom of the Mac window; on Apple TV a Now Playing button joins the top bar (a bottom bar
  would fight focus). Now Playing: the cover over a blur of itself, song, format ("FLAC · 24-bit
  · 96 kHz"), time (a slider where there's a pointer or touch, a bar on TV), shuffle / previous /
  play / next / repeat, and Up Next beside it (under it on iPhone, behind a button).
- **Not yet:** the Music home and playlists (steps 2 and 3); reordering Up Next by drag;
  remembering the queue across launches; the owner's listening pass on each device (gapless by
  ear, background play, Control Center, the Mac's media keys, AirPlay).

## Watch and Listen: one app, two modes (owner, 2026-11-30)

Owner: a music app and a video app are different things; one tab bar holding Movies, TV Shows and
Music conflated them, and music playing on while browsing movies mixed the two. Two separate apps
(six targets) were turned down as too much to maintain.

- **Two modes, a hard switch.** Watch: Home · Movies · TV Shows. Listen: Home · Songs · Albums ·
  Artists (Playlists joins after Home with M9 step 3, when playlists sync). The switch sits at the
  end of the top bar's sections after a hairline, with an icon and a faint outline in the tabs'
  own grey (`ModeSwitchButtonStyle`; a glass fill when focused, like a tab), so it reads as changing
  the app rather than the section without standing out (owner: amber at rest was too loud). iPhone: a
  tab after the sections that switches instead of being selected. Accounts with only one kind of
  library see no switch, and a mode without libraries falls back to the other.
- **The boundary is the launch logo.** Switching fades out what plays (music over 0.7 s via the
  output's volume; a video closes), shows the launch logo animating in again, reads the new mode's
  Home under it, and swaps in a fresh shell (`MainShell.id(mode)`) no sooner than the launch
  logo's time (`LibraryModel.switchMode`). Nothing from one mode plays in the other: Watch has no
  mini player or Now Playing button. The mode is remembered (`AppSettings.mode`); the app opens
  in it, its Home read while the logo shows. A Top Shelf link opened in Listen switches to Watch
  first.
- **Shared screens.** Both modes use the same top bar, search page, grids (`BrowseScreen`, with a
  song-list layout for Songs), shelves, hero and cards; only the sections, search scopes
  (Watch: All · Movies · TV Shows; Listen: All · Songs · Albums · Artists) and prompts differ.
  Search no longer crosses modes. Listen's Home is `MusicHomeScreen` over `MusicHomeModel`:
  On Repeat and new albums in the hero, then Recently Played, Mixes for You (the planner's album
  genre, decade and artist rows played as shuffled songs), Your Top Songs, Recently Added,
  Artists You've Played, Forgotten Favourites and album rows. A song played to its end now counts
  in the cache at once (play count, last played), so these follow along without a sync.
- **Supersedes** "Music is not on Home" above: music has its own Home, in Listen.
- **Tabs are never amber** (owner, 2026-11-30): amber is for primary buttons (Play: white, amber
  when focused). A focused tab (and the mode switch) gets a glass fill and white text; the
  selected tab stays white, and in-page tabs (seasons, Extras) underline the selected one in white.

## Now Playing is a presentation screen (owner, 2026-11-30)

Owner: Now Playing is the screen on the TV at parties and events; it should be beautiful, and it
opens whenever music starts.

- **Opens on play, every device.** `MusicPlayer.play(_:startingAt:shuffled:)` (every way music
  starts: a song, album, artist, mix, shuffle, or Play Next / Add to Queue with nothing loaded)
  sets `showsNowPlaying`. Moving within the queue (next, previous, jump) leaves it as it is.
- **Look.** The cover large on the left, as tall as the screen allows (TV ≈ 740 pt); beside it a
  "Now Playing" eyebrow with dancing amber bars ("Paused" and still when paused), the title big
  (84 pt TV, 44 Mac), artist, album · year, and the format in a hairline capsule (a waveform marks
  lossless). Behind: the cover's colours, blurred once into a 96 px bitmap (`BlurredArtwork`) and
  drawn huge, two copies turning against each other and drifting, under a dark veil (darker with
  Increase Contrast); still with Reduce Motion. A new album crossfades; the next song's cover is
  prefetched so the change is one crossfade. iPhone keeps its vertical layout with the same backdrop.
- **Presentation when idle.** While music plays, the controls and close button fade after 6 s
  without input; what's up next (cover, title · artist) takes their place. Any input brings them
  back: on Apple TV a wake surface takes focus while they're hidden, so the first press or swipe
  only wakes (play/pause still plays/pauses); the pointer on the Mac, a tap elsewhere. Never while
  paused, with Up Next open, with VoiceOver, or on iPhone. Up Next opens in place of the song's
  details; Back closes it first. Mac: Space, ⌘← / ⌘→.
- **The screen stays on** while Now Playing shows and music plays (`ScreenAwake`, now held per
  reason: video and Now Playing). Supersedes "music never holds the screen awake" for this screen
  only; music in the background still never does.

## Buttons fit their text (owner, 2026-11-30)

`ActionButtonStyle` labels keep their natural width (`fixedSize`): a row of buttons in a narrow
column (heroes, title pages) no longer truncates one ("Go to Albu…"). Full-width buttons still
grow, but never below their text.

## Focused tabs get the white ring; a chosen tab keeps focus (owner, 2026-11-30)

- A focused top-bar tab (and the Watch / Listen switch) shows the white focus ring of a focused
  secondary button, over its glass fill. On the selected tab, already a white pill, the ring
  stands just outside it. Still never amber.
- **Apple TV:** each tab's page has its own top bar (`stack(for:).id(tab)`), so the pill that was
  pressed went away with the old page and focus fell to the avatar. Choosing a tab now records it
  (`MainShell.tabToFocus`), and the new page's bar focuses that tab as it appears. Only after a
  choice in the bar: returning from a title's page still lands on the poster that opened it.

## Now Playing controls: simple (owner, 2026-11-30, from a mockup)

One evenly spread row of bare icons, no glass: shuffle, previous, a large solid white play/pause
circle (amber when focused, like Play everywhere), next, repeat, Up Next (`music.note.list`, the
row's last control on every device; iPhone's separate Up Next button is gone). A toggle that's on
is amber with a dot under it. Apple TV shows the focused control's name under it ("Pause").
The time is a white bar on a faint track (thicker while dragged; drag to seek where there's a
pointer or touch, VoiceOver adjusts by 10 s), with monospaced times under it. The "Now Playing" /
"Paused" eyebrow with its bars stays.

## Now Playing, closer to the mockup (owner, 2026-11-30)

- The "Now Playing" eyebrow, its bars, and toggles that are on take the cover's colour,
  brightened (`BlurredArtwork.Made.tint`: the blur's average colour at full brightness and a
  moderate saturation; near-grey covers give off-white). Play still turns amber when focused.
- The backdrop is darker: a deep wash of the cover's colours.
- No file format (FLAC, AAC) on the screen.
- Smaller controls (play circle 88 pt on TV, 50 on the Mac), and one block beside the cover,
  centred, with equal gaps from the song to the time and from the time to the controls.

## Now Playing, calmer (owner, 2026-11-30)

Supersedes parts of "Now Playing is a presentation screen" above:
- **Still, darker background:** the cover's blur no longer turns or drifts; the veil over it is
  darker (64 %, 78 % with Increase Contrast, plus a darker edge).
- **"Now Playing" in the cover's colour:** the eyebrow and its bars take the cover's average
  colour at near-full brightness (`BlurredArtwork.tint`); a cover with little colour keeps the grey.
- **No format** (FLAC / AAC, bit depth, rate) on the screen.
- **Song details sit low,** just above the time bar, rather than centred in the column.
- **Close** is a plain white chevron at the top left (briefly top centre), not a glass button.
- **Up Next has no Clear button.**

## Up Next: a system list; choosing a song plays only it (owner, 2026-11-30)

- Up Next is a `List`: swipe a song left for a red Remove (Mac trackpad, iPhone, iPad); Apple TV
  keeps the context menu (long press). Its look is unchanged (clear rows, no separators).
- **Choosing a song plays it and takes only it out of Up Next** (`MusicQueue.playNow`): it moves
  to just after the current song and becomes current; the songs that were before it stay to come.
  Before, it jumped ahead, sending everything before it to history. (`jump(to:)` stays for the
  engine moving on by itself.)
- Now Playing's close chevron is drawn at 55 % white.

## Mini player: Apple Music's pill (owner, 2026-11-30)

- **iPhone, iOS 26.1+:** the mini player is the tab bar's accessory (`tabViewBottomAccessory`), and
  the tab bar shrinks while scrolling down (`.onScrollDown`), so the pill slides in beside it with
  the cover, the song's name and play/pause. Listen only; Watch's tab bar is unchanged.
- **Mac, iPad, older iPhone:** a floating glass pill only as wide as its content (the song's name
  grows it up to 220 pt, then truncates). Scrolling a page down shrinks it a little: the cover,
  the song and artist (up to 170 pt) and play/pause; scrolling up, being back at the top, changing tab or (Mac) pointing at it opens it.
- **Stop (■, `stop.fill`, drawn like Play and Next)** after Next stops the music and clears the queue; the pill goes away.
- Swiping the pill sideways changes the song; the song cross-fades and play/pause morphs.

## Now Playing, after a design review (owner, 2026-11-30)

- **Two control rows.** Transport (previous, play/pause, next) centred under the time bar with
  even gaps. Below: shuffle and repeat on the left; Up Next on the right, with the output picker
  (AirPlay, Bluetooth: `AVRoutePickerView`, iPhone and iPad) before it; the Mac's volume slider in
  the middle. The on-dot and Apple TV's focused-name caption hang under an icon without taking
  layout room, so icons share a centre line.
- **Volume** (`MusicPlayer.volume`, Mac): the music's own level under the system's, applied at the
  output; fading out scales from it. Not remembered across launches yet. iPhone, iPad and Apple TV
  use the hardware / system volume.
- **The column lines up with the cover:** status and song at the cover's top edge, the controls
  ending at its bottom edge. Supersedes "song details sit low" above.
- **No "Now Playing" label** (redundant on this screen): the tinted bars alone while playing,
  "Paused" beside them when paused.
- **The cover is centred vertically** (equal padding above and below).
- **Not yet:** a favourite / like button (needs rating support in the backend: PlexKit, MediaCore,
  the store) and a "…" menu (Go to Album / Artist: Now Playing sits outside the shell, so it needs
  a way to close and navigate the current tab).

## Now Playing, review partly undone (owner, 2026-11-30)

Supersedes parts of "after a design review" above (owner: the two-row layout looked wrong):
- **One control row again**, level with play/pause: previous, play/pause and next centred under
  the time bar (laid over the rest, so play/pause stays centred); shuffle and repeat at its left
  end, the output picker (iPhone, iPad) and Up Next at its right. iPhone: shuffle, previous,
  play, next, repeat spread evenly, with the output picker and Up Next beneath.
- **The song sits low again**, just above the time bar.
- **No volume slider** (and no `MusicPlayer.volume`): the system's volume only.
- Kept from the review: no "Now Playing" label (bars; "Paused" when paused), the cover centred
  vertically, the AirPlay picker on iPhone and iPad.

## Now Playing: the cover makes room for the controls (owner, 2026-11-30)

On Apple TV the controls row was narrower than shuffle + repeat beside the centred transport, so
repeat overlapped previous. The row now has a minimum width worked out from its own sizes
(`NowPlayingControls.minimumWidth`: the transport plus, each side, two controls and a gap; 8 %
more on Apple TV for the focus lift), and the cover shrinks to leave it (TV ≈ 670 pt). When that
would leave the cover under 40 % of the height (or 200 pt), the screen uses the iPhone layout, as
a narrow window already does.

## Now Playing: the cover is the screen (owner, 2026-11-30)

Supersedes the side-by-side layout above (cover left, song and controls right) on TV, Mac and iPad.
- **Centred cover**, about 62 % of the height, a little above the middle, over its dark blur.
  Under it, hanging (so the cover never moves): the song on one small line right under the cover
  (bars in the cover's colour · title · artist), the time bar, one row of controls; the bar and the
  controls span nearly the screen's width, shuffle and repeat at the far left, Up Next at the far
  right (owner, 2026-11-30) (play circle
  76 pt TV / 46 pt Mac; previous, play, next centred; shuffle, repeat left; output picker and
  Up Next right). No album, year, format or status text.
- **Idle (playing, no input for 6 s):** the cover and the song's line only; the time bar fades
  with the controls. The time bar runs nearly the screen's width (inside the margins), not the
  cover's (owner, 2026-11-30).
- **Apple TV with the controls hidden:** click plays/pauses, left/right skip (the cover slides in
  the way the music went; a fade with Reduce Motion), down opens Up Next, up shows the controls.
  Up Next is the same list as on Mac and iPad, on the right beside the cover (owner, 2026-11-30:
  not a row of covers along the bottom); long press to remove. Mac and iPad swipe to remove.
- **Mac / iPad / iPhone:** clicking or tapping the cover plays/pauses; swiping it sideways skips.
- **iPhone** keeps its vertical layout, with the song trimmed to title and artist.
- Not built: covers of the previous/next song peeking at the edges (option to try later).

## Now Playing: neighbouring covers, centred close (owner, 2026-11-30)

- **Previous and next covers peek beside the current one** (TV, Mac, iPad): 72 % of its size,
  at a third opacity, at its height; they crossfade as the queue moves. Click or tap one to go
  there (Apple TV: left/right on the remote). Hidden while Up Next is open and at the queue's ends.
  A button in the controls' right group (before Up Next) turns them on and off; remembered
  (`AppSettings.nowPlayingShowsNeighbours`, on by default). Supersedes "Not built: covers peeking".
- **The close chevron is at the top centre.**

## Now Playing: more vibrant, a crate of covers (owner, 2026-11-30)

- **Lighter, livelier background:** the veil over the blurred cover is 34 % (60 % with Increase
  Contrast) with a lighter edge, and the blur is more saturated. Supersedes "still, darker".
- **Up to three covers each side**, nearest first (72 %, 58 %, 47 % of the cover; 60 %, 40 %,
  24 % opacity), each tucked a little under the one inside it, the outer ones running off the
  screen. They keep their identity, so the row glides along as songs change. Clicking one plays
  that song (`playNow`: only it leaves Up Next; one already played is jumped back to).
- The close chevron stays: hidden on Apple TV and in idle; Esc closes on the Mac, and it's
  iPhone's only way out.

- **Revised:** the neighbouring covers sit side by side with an even gap (no overlap), smaller
  (50 %, 44 %, 38 % of the cover), and solid: darkened by a veil (35 %, 50 %, 62 %) instead of
  transparency, so no cover shows through another.

- **The background moves again, gently** (owner): the blur wanders about 4 % of the screen and
  breathes in scale (1.17–1.27) on 41 / 47 / 59 s periods; no rotation; 30 fps; still with Reduce
  Motion. Supersedes "no movement".

- **The chevron puts away what's on top** (owner: with Up Next open it looked like it would close
  Up Next, and closed the player): Up Next first, then Now Playing, like Back; Esc the same. The
  Up Next panel's own ✕ is gone.

## Playlists: the backend layer (M9 step 3, 2026-11-30)

Owner: playlists will be a large part of the app and must work flawlessly, so the abstraction
comes first, before any store or UI. Plex behaviour it relies on: docs/plex-api-notes.md, "Playlists".

- **MediaCore owns the vocabulary** (`Models/Playlist.swift`): `Playlist` (`PlaylistID`, its own
  type so it can't be passed as an item; `kind` audio/video; `isSmart`; `image` = the user's
  picture, else the server's mosaic, whose path changes with every edit), `PlaylistEntry`
  (`PlaylistEntryID` is the entry's handle, not the item's ID: the same song can be two entries on
  backends that allow it), `PlaylistAddResult` (requested / added / skipped) and
  `PlaylistCapabilities` (Plex: no duplicates, pictures yes, creates audio and video).
- **`MediaServerBackend.playlists`** returns a `PlaylistBackend`, nil by default, so fakes and
  future backends opt in. Reading takes IDs; edits to contents take the `Playlist`, so they're
  checked before anything is sent.
- **Refusals are checked locally first** (`Playlist.rejection(for:)`): smart playlist, wrong
  kind (a song into a video playlist is HTTP 400 on Plex), item from another server, empty title,
  nothing to add. They throw `PlaylistRejection` (MediaCore's own error, worded in `UserMessage`),
  and the same check lets the UI offer only playlists that take an item. `MediaError` gained no
  case.
- **Reordering:** Plex moves one entry per request (after another, or first). `PlaylistReorder`
  turns any new order into the fewest moves (keep the longest run already in order, move the
  rest after their new predecessor, in order; one drag = one move) and can apply moves locally for
  showing an edit before the server confirms it. Tested on all 720 orders of six and random
  orders of up to 120, and live (a full reverse).
- **Plex quirks handled in PlexKit, not callers:** one playlist is read from the list, never
  `GET /playlists/{id}` (which marks it changed); an empty playlist is created with the library
  root as `uri`; "to the start" sends no `after`; removing an entry that's already gone is
  success; adds of more than 100 items go out in batches (create, then adds); smart playlist
  entries get stable, non-numeric IDs (`item-<key>`) since Plex gives them none.
- **Not built yet:** the local copy and sync (compare each playlist's `updatedAt`, which has
  whole-second resolution: a playlist whose `updatedAt` isn't before the last fetch minus a
  second counts as changed; smart playlists refetch when opened), the UI, smart-playlist rule
  editing, and removing a custom picture (no verified Plex call).

## Playlists: the local copy (M9 step 3a, 2026-11-30)

Owner's calls for the playlist UI to come: modelled on Spotify where Plex allows it. "Add to
Playlist" in every song, album and artist menu, with a picker (search, New Playlist on top, most
recently changed first) that **greys out playlists already holding the item** (Plex can't hold a
song twice, so there's no "add anyway"); a toast confirms. Playlists get a **row on the Music
home** as well as their own section in Listen. Removing a song has Undo; deleting a playlist asks.

- **LibraryStore keeps every server's playlists** (`v3-playlists`): `playlist` (the `Playlist` as
  JSON plus columns to sort and compare) and `playlistEntry` (position, the entry's handle, the
  item's key, and the entry's own `MediaItem` JSON so a video playlist's episodes or a song outside
  the cache still play; reading overlays the library's watch state where the item is cached).
  Rows hang off `server`, so forgetting a server or erasing the cache (user switch) takes them too.
- **Sync rides on each server's library sync** (`LibrarySync`, after the libraries): list all,
  delete what's gone, fetch the entries only of playlists whose `updatedAt`, item count or duration
  differ from the listing they were last fetched with. That replaces the earlier note's "updatedAt
  not before the last fetch minus a second": the fetch time is the device's clock and `updatedAt`
  the server's, so comparing them breaks with clock skew. The count/duration check catches most
  same-second edits; a move in the same second as the previous fetch is the one change it can
  miss, until the next edit. A playlist failure is logged and leaves the library sync successful
  (`SyncReport.playlists` nil).
- **Edits made here win over an older sync.** AppCore will write its edits straight to the store
  (`savePlaylist`, `saveEntries`), which stamps `editedAt`; a listing or fetch that started before
  that stamp doesn't overwrite the playlist, and the next sync fetches it again (by then the
  server has the edit).
- **"Already in it"**: `playlistMembership(of:)` says how many of some items each playlist holds:
  the picker greys out a playlist holding all of them (an album's songs, say).
- **Smart playlists** are fetched with the rest, and again whenever one is opened
  (`LibrarySync.refreshEntries`, which also forgets a playlist deleted elsewhere).
- **Recently played**: Plex doesn't count a playlist as played when its songs are sent one by
  one, so the app notes plays started here (`markPlaylistPlayed`) and orders by the later of that
  and the server's `lastViewedAt`.
- **Tests**: `PlaylistStoreTests` against `FakePlaylistServer` (MediaCoreTestSupport, Plex's
  behaviour: no duplicates, whole-second `updatedAt` bumped by every edit, smart playlists not
  editable by entry), which the AppCore model tests will reuse.
- **Next (3b):** `PlaylistsModel` in AppCore: check, apply locally, send, store what the server
  returns, roll back with a message on failure; one playlist's edits in order; Undo for remove.

## Playlists: the model (M9 step 3b, 2026-11-30)

`PlaylistsModel` (AppCore, `library.playlists`) is everything the playlist UI calls.

- **Edits show at once.** Each playlist opened or edited keeps the entries the server last
  confirmed (`base`) and the edits on their way (`pending`); the screen shows the base with the
  pending edits applied. A failed edit is dropped from `pending`, which takes it back on screen
  without disturbing later edits (a failed move followed by a good add leaves the add), and an
  alert says why. A playlist deleted elsewhere (404) is fetched again and goes away.
- **One playlist's edits go in order** (each waits for the one before), so a drag's several
  moves and a quick add-then-move can't interleave. Different playlists don't wait for each other.
- **Songs added here get stand-in entry IDs** (`local-…`) until the server gives theirs (after
  the add, the entries are fetched and matched by item); later edits naming the stand-in are sent
  with the real ID, and stand-ins never reach the server.
- **Undo for removal** adds the songs again and moves them back to their old indices among what's
  there now (`PlaylistReorder`, so few moves). Plex gives re-added songs new entry IDs; the old IDs
  become stand-ins for them. Works also when Undo comes before the removal was sent.
- **What's shown is saved to the store** (one save after another), so the picker's "already in it",
  rows and other screens agree, and `editedAt` keeps an older sync from overwriting it. Only the
  confirmed fields are saved: a rename that fails doesn't stick in the cache.
- **Albums and artists go to the server as one request** (Plex adds their songs); locally their
  songs (from the cache, else the server) are shown at once. The notice counts what the server
  says it added: "Added 3 songs to …", "Added 2 of 3 songs to …", "Already in …".
- **Picker** (`choices(for:)`): the items' server's playlists of the right kind, not smart, most
  recently changed first, each with `alreadyHoldsAll` (owner: greyed out, not "add anyway").
- **Lists:** `playlists` in a chosen order (default recently played) and `recent` (music, most
  recently played, 20) for the Music home row. Playing a playlist notes the play.
- Renames show at once and revert on failure; deleting hides at once and comes back on failure.
- **Tests:** `PlaylistsModelTests` (19) against `FakePlaylistServer`, which can hold requests to
  check what's shown while they're on their way.
- **Noticed, not fixed:** running several AppCore suites together sometimes crashes in
  `PlayerModel`'s `unowned let library` (a test's `LibraryModel` released while a player still
  refers to it); it happens without the playlist changes too.
- **Next (3c):** the UI: Playlists section in Listen, the Music home row, the playlist page, Add to
  Playlist in menus with the picker and toasts, the edit sheet (Move on Apple TV), Save Queue as
  Playlist.

## Tests don't stream video from the server (2026-12-01)

- **Why:** the live playback suites (`NativePlaybackIntegrationTests`, `NativeAudioTracksIntegrationTests`,
  `MPVPlaybackIntegrationTests`, `MPVSwiftUIHostingTests`) ran whenever the Debug app had signed in:
  they opened on-screen windows, took minutes, and failed with the network.
- **Now:** they need `PLEX_TEST_PLAYBACK=1` (`LiveSync.playback`). What only the real files could show
  (DV P5 with in-band parameter sets, P8.1 hev1 MP4, P7 FEL → 8.1 and base layer, TrueHD 7.1, five
  audio tracks) is PlaybackKit's `ServerClipTests`, on half-second stream copies (12 frames, ~22 MB in
  all) in `Fixtures/clips` (git-ignored: the owner's films). `ServerClipRecorder` in AppCoreTests
  cuts them (`RECORD_CLIPS=1`); the suite skips without them. The planner's choices for those files
  are already covered offline by the canonical fixtures, so the clip tests hand the engine the plan.
- **No windows:** tests that need a layer in a window use `OffscreenWindow` (borderless, far off every
  screen, accessory activation policy, so no Dock icon); it records an issue if the window lands on a screen.
- Server API tests (PlexKit integration, `LibrarySyncIntegrationTests`) still run with a session; they
  play nothing.

## Listen's Library tab (2026-12-02)

- **Why:** Listen had seven tabs (Settings, Home, Playlists, Songs, Albums, Artists, Search). The
  iPhone's tab bar holds five; the rest went under the system's More tab, whose own navigation
  stacked a second back button on every page opened from there.
- **Now:** on every device Songs, Albums and Artists are one **Library** tab (`MainTab.library`),
  a menu of Artists, Albums and Songs (`MusicLibraryScreen`), each opening its page
  (`Route.musicSection`) with its own library choice. Listen: Settings, Home, Playlists, Library, Search.
- A library grid that is a tab's first page (Movies, TV Shows) no longer turns the system's
  navigation bar on (`BrowseScreen.pushed`).

## Mac list rows are buttons, not navigation links (2026-12-02)

- **Why:** on the Mac a `NavigationLink` in a `List` selects its row, and nothing deselects it when
  you come back: the row stayed blue until a click elsewhere. It isn't the page controller
  (`MacPageStack`): a real `NavigationStack` did the same.
- **Now:** a Mac list row (`RouteLink(isRow: true)`) is a button through `openRoute`, drawn by
  `MacListRowStyle`: the whole row clicks, a chevron at the end, the accent colour only while
  pressed. `hostsRouteLinks` (the stand-in navigation stack those links needed) is gone.

## M9 signed off (2026-12-02)

- The owner signed off on Listen mode after their own listening pass. M9 (music) is done; the README
  roadmap marks it so.

## Back in the players: one press per step, no dead zone (owner, 2026-12-02)

- **Was (2026-12-01):** a Back within a second of one that put something away did nothing, so a
  normal-pace double press couldn't leave by accident. In use it made the player feel stuck: after
  Back hid the controls, the next Back was swallowed, and only a snap double press left.
- **Now (`PlayerControls.back`, movie player and Now Playing):** each Back takes one step — the
  open layer (panel, Up Next, scrub, the row of option buttons → timeline), then the controls, then
  the player. With the controls hidden, one Back leaves. Two quick Backs (under 0.25 s) leave from
  anywhere, e.g. with Subtitles focused.

## The player never waits forever, and never blocks the main thread on mpv (2026-12-05)

- **Seen (owner, Apple TV):** choosing an SRT subtitle sometimes loaded forever; Back then turned
  the screen grey, Back again left the app, and reopening it showed the same grey screen until a
  force quit. Once also without touching subtitles. Not reproduced at a desk; these are the paths
  that could produce it, all fixed.
- **Conversions had no open deadline** (`Timeouts.load(for:)` was nil for them). With Auto quality
  on a conversion, a subtitle choice reopens a new conversion with it burned in; a server that never
  started it left the spinner up for good. Now 90 s (`Timeouts.conversionLoad`), then the current
  stream plays on and the alert offers Try Again.
- **Cancelling now always ends an engine wait** (`ResumeOnce`), deadline or not. Before, a wait with
  a deadline ignored cancellation, so Back or a newer choice waited it out.
- **mpv on the main thread:** `stop` now runs without waiting for mpv's core (`commandAsync`,
  `setPropertyAsync`), and `mpv_terminate_destroy` runs on a background queue with the layer kept
  alive until it's done (`MPVTeardown`). Both used to wait on mpv's threads from the main thread;
  retiring the MoltenVK swapchain can itself wait on Core Animation (the main thread): a freeze for
  a network timeout, or a deadlock.
- **mpv sidecars are downloaded by the app** (`MPVEngine.localSidecars`, within
  `SidecarLoader.downloadDeadline`) and `sub-add`ed as local files. mpv fetching the URL itself did
  it on its core thread, and every synchronous mpv call (pause, property reads) waited behind it.
- **Subtitle downloads have a total deadline** (20 s), not only the per-packet `timeoutInterval`.
- **`PlaybackSession.stop` stops everything local first** (a switch or reopen under way, the
  player), then sends the final progress report: a hung server can't keep playback going after Back.
- **Closing always finishes:** the load under way is cancelled on Back (`PlayerModel.runLoad`), and a
  watchdog takes the player off screen after 12 s whatever is still pending (`closeWatchdog`).
- **Failures are recoverable from the alert:** subtitle, audio and quality changes that fail show a
  native alert with Try Again (`LibraryModel.showAlert(_:retry:)`); cancelled choices show nothing.
  A failed subtitle choice shows Off in the menu (what's on screen), and AVPlayer no longer lets a
  slow sidecar download overwrite a newer choice.
