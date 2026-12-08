# Orpheum

Native Plex client for Apple TV, Mac and iPhone (movies, TV, music). Swift 6 strict concurrency,
SwiftUI, local Swift packages, XcodeGen. No backend of our own: the media server is the source of truth.

## Packages (dependency direction →)

`Apps → AppUI → AppCore → {LibraryStore, PlaybackKit(→PlaybackPlanner), DesignSystem, PlexKit} → MediaCore`

| Package | Holds |
| --- | --- |
| MediaCore | Models, errors, `AccountProvider`/`MediaServerBackend` protocols. No dependencies, never names a backend. |
| PlexKit | Everything Plex. Public surface: `PlexAccountProvider`, `BackendKind.plex`. |
| LibraryStore | GRDB cache, sync, FTS5 search, home-row facts, playlists. |
| PlaybackPlanner | Pure `plan(...)`: engine, tracks, DV/HDR/audio handling. Foundation + MediaCore only. |
| PlaybackKit | `PlayerAdapter` engines (Native, AVPlayer, MPV), `PlaybackSession`, music engine. |
| AppCore | Observable models, settings, composition root (`Composition/LiveBackends.swift`). |
| DesignSystem | Shared components, `Metrics`, `Palette` (every colour). |
| AppUI | Every screen. App targets hold only scenes, windows, menus, platform input. |

## Rules (enforced by `scripts/lint-boundaries.sh` where possible)

1. Plex URLs/headers/DTOs only in PlexKit; PlexKit imported only by `AppCore/Composition/`.
2. AVKit/libmpv only in PlaybackKit (AVKit also in `Platform/` for the TV display manager).
3. GRDB only in LibraryStore. AppKit/UIKit only in `Platform/` files behind `#if os(...)`.
4. Colours only in `DesignSystem/Theme/Palette.swift`. `AVSampleBufferRenderSynchronizer` only in `PlaybackClock`.
5. Shared code builds for macOS, tvOS and iOS. Every control works with tvOS focus (no hover-only).
6. Never commit or log tokens, server URLs or personal fixtures. Tokens live in the Keychain.
7. Verify server behaviour against a real server before relying on it; record it in `docs/plex-api-notes.md`.
8. Tests come with the code. No force-unwraps outside tests; `public` only when another module needs it; `os.Logger` per module.
9. Comments say *why*, briefly. No history ("was", dates, who asked): that belongs in git and `docs/decisions.md`.

## Commands

```sh
xcodegen generate            # after pulling or editing project.yml
./scripts/make-fixtures.sh   # test media into Fixtures/media (needed once)
./scripts/quick-check.sh PlaybackKit   # day to day: lint, the named packages' tests, app builds,
                                       # incremental in Xcode's own DerivedData, low priority
./scripts/test.sh            # full from-scratch run, every package on macOS/tvOS/iOS (heavy)
ONLY=PlexKit ./scripts/test.sh   # one package; also SKIP_IOS=1, SKIP_APPS=1
```

Tests need no server or sign-in: server suites run against `FakePlexServer` (PlexKitTestSupport).
Opt-in live runs (the same checks, against the real account): `PLEX_TEST_LIVE=1` reuses the Debug
Mac app's sign-in (`~/Library/Application Support/OrpheumDev/session.json`), or set
`PLEX_TEST_TOKEN`/`PLEX_TEST_URL`. `PLEX_TEST_PLAYBACK=1` streams video, `PLEX_TEST_TRANSCODE=1`
server conversions, `PLEX_TEST_MUTATIONS=1` writes watch state and playlists (each implies live).
Re-recording: `RECORD=1` (Plex fixtures), `RECORD_CANONICAL=1`, `RECORD_PLANS=1` (planner goldens),
`RECORD_CLIPS=1` (DV clips).
`SEARCH_SCALE=1` runs the 10k-title search benchmark.

## Docs

- `docs/decisions.md`: current rules and why, by topic. Update it when a decision changes.
- `docs/playback-architecture.md`: the planner. `docs/native-engine.md`: the native engine.
- `docs/plex-api-notes.md`: verified Plex behaviour. `docs/diagnostics.md`: error codes and reports.
- `docs/licenses.md`, `docs/app-store/`: release obligations and submission.
