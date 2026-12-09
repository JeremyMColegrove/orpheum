# Decisions

The current rules and the reasons behind them, grouped by topic. Each entry is the decision as it
stands; the history of how it got there is in git (`git log -p docs/decisions.md`).

## Build, dependencies, signing

- **MPVKit pinned exactly (`1.1.0-n9.0.2`), LGPL product** (`MPVKit`, not `MPVKit-GPL`, which would
  make the app GPL). It ships prebuilt binaries per tag, so upgrades are deliberate. Its static
  libraries need CoreGraphics, CoreText, IOSurface, QuartzCore (and UIKit/OpenGLES on iOS/tvOS)
  that its manifest doesn't link; PlaybackKit's `linkerSettings` links them. Revisit on upgrade.
- **GRDB pinned (`7.12.0`)** over the system SQLite. `SQLiteCapabilityTests` checks FTS5 trigram.
- **`project.yml` is the source of truth**; the `.xcodeproj` is generated and git-ignored. It
  declares a shared scheme per app (xcodegen deletes Xcode-made ones).
- **Signing lives in `Config/Shared.xcconfig`**, overridden by the git-ignored
  `Config/Local.xcconfig` (team ID, `CODE_SIGN_IDENTITY[sdk=…] = Apple Development`). Target
  settings set no signing keys, since they'd override the xcconfig. With a team, the Mac Keychain's
  "Always Allow" survives rebuilds; ad-hoc builds ask again each time. The TV app and Top Shelf
  extension need the app group `group.<bundle prefix>` in the team's account.
- **macOS sandbox** with `network.client` only. ATS allows local networking (LAN Plex servers are
  often plain HTTP on an IP); remote connections need HTTPS.
- **Deployment:** macOS 15, tvOS 18, iOS 18. Minimum tested Apple TV: 4K 3rd gen (A15).
- **FFmpeg logs errors only** (it writes to stderr and could print URLs with tokens). mpv log lines
  drop URL query strings (`MPVEngine.redactingQueries`).

## Module boundaries

Dependency direction is enforced by the manifests; the rest by `scripts/lint-boundaries.sh`
(run by `test.sh`). Comment lines are ignored by the lint.

- **MediaCore** is the app's vocabulary (models, `MediaError`, `AccountProvider`,
  `MediaServerBackend`) and depends on nothing. Its code never names a backend.
- **PlexKit's public surface is `PlexAccountProvider` and `BackendKind.plex`.** Only
  `AppCore/Composition/LiveBackends.swift` imports it. A new backend (Jellyfin) is a sibling
  package plus a line in `Composition/`.
- **PlaybackPlanner** imports only Foundation and MediaCore; PlaybackKit re-exports it.
- **AVKit/libmpv only in PlaybackKit**; AVKit elsewhere only in `Platform/` for the TV's display
  manager. **GRDB only in LibraryStore.** **AppKit/UIKit only in `Platform/` files**, behind
  `#if os`/`canImport`.
- **Every colour is in `DesignSystem/Theme/Palette.swift`.** Data colours (a title's ambient
  colours, the subtitle colour) go through `Palette.color(red:green:blue:)`.
- **Only `PlaybackClock`** (and the launch warm-up) may touch `AVSampleBufferRenderSynchronizer`.
- **AppUI** holds every screen; app targets keep only scenes, windows, menus and platform input.

## Account and Keychain

- **One Plex account, many servers, all usable at once.** No "current server". Sign-in is the
  link-code (PIN) flow only, the same on every device (`strong=false` PINs: short codes for
  plex.tv/link). The QR encodes `https://www.plex.tv/link/?pin={code}`.
- **Keychain** (service `app.orpheum`, `AfterFirstUnlockThisDeviceOnly`): `clientIdentifier`
  (generated once, kept on sign-out, so Plex sees one device) and `account.session` (an
  `AccountSession` JSON, so the app opens signed in while offline). Writes update in place. On
  macOS this is the login keychain (the data-protection keychain needs a team ID).
- **On launch** the saved account shows at once and is re-checked: a 401 signs out, offline keeps
  it. A sign-out or new sign-in during the check wins over its late result.
- **Sign-out** (asks first, except the Mac menu command) forgets the sign-in, servers and cache.
- **Plex Home:** switching user saves the new session and erases the library cache *before* opening
  the new library; any failure keeps the current user. The current user is matched by name.
- **Debug session file for tests:** Debug Mac builds write
  `~/Library/Application Support/OrpheumDev/session.json` (0700 folder, 0600 file) on sign-in and
  launch, delete it on sign-out. `MacApp-Debug.entitlements` grants that folder only; Release has
  no exception. Live tests read it, only when asked for (below); `PLEX_TEST_TOKEN`/`PLEX_TEST_URL`
  override.

## Servers and connections

- **`ItemID` = (server machine identifier, key).** Keys are unique only within a server.
- **Connection choice:** probe every connection's `/identity` in parallel (3 s), requiring the
  machine identifier to match. A working local one wins at once; otherwise the lowest-latency
  remote (others get 300 ms more after the first answer), relay last. Not remembered between
  launches: it would save almost nothing.
- **Network failures are retried before a server shows as unavailable:** the server list and each
  connection are tried again after 1 s and 3 s (`LibraryModel.networkRetryDelays`), while the
  server stays "Connecting…". The first attempts after sign-in often fail for a moment (Local
  Network prompt still up, cold DNS for `*.plex.direct`, a server waking). Other failures (refused
  sign-in, remote streaming not allowed) show at once. After a link code is used, the account
  lookup is retried too: the code can't be used again.
- **No plain HTTP unless the user allows it** (Settings, read at launch). `/identity` is
  unauthenticated, so a LAN impostor could otherwise receive the token.
- **Shared servers use their own `accessToken`** from resources.
- **A 401 from a media server is `serverAccessDenied`**, not `unauthorized`: one revoked share
  doesn't sign the account out.
- **Base paths are kept** (servers behind a reverse proxy at `https://host/plex`).
- **Tokens in URLs** only where players and image loaders can't send headers (image, direct-play,
  subtitle URLs). Absolute external image URLs never get the token. None of these are logged.
- **Lenient decoding:** every field optional, arrays decoded element by element; one bad item is
  skipped and paging advances by what the server returned.
- **Units:** models use seconds and `Date`; Plex's milliseconds stay inside PlexKit.
  `releaseDate` is a `CalendarDate` (never shifts a day).
- **External IDs** (`imdb`, `tmdb`, `tvdb`, `plex://`) are on every item (`includeGuids=1`). The
  same title on several servers is matched on any shared ID and shown once with several sources.
- **Remote streaming refused** (HTTP 403 on a remote/relay connection) maps to
  `remoteStreamingNotAllowed`, an alert with no retry. Unverified; see plex-api-notes.md.
- **Plex conversions need `X-Plex-Client-Profile-Name=Generic`**, or Plex returns 400 for an
  unknown client.

## Library cache and sync

- **One SQLite file in Caches, disposable.** `LibraryStore.open(at:)` recreates it when missing,
  damaged or from a newer app version. A lost cache costs one full sync. Settings and tokens
  never live there.
- **Schema:** `server → library → item` (unique `(serverID, key)`), genres, people/credits,
  collections, `mediaVersion`, `externalID`, `syncState`, `playlist`/`playlistEntry`, FTS5
  `itemSearch`. Each item stores its `MediaItem` JSON (`payload`); watch-state columns override it.
- **Sync per (library, item type).** Full listing on the first sync and after 24 h; otherwise
  incremental from the latest *server* timestamp seen (`updatedAt`, `lastPlayedAt`), so device
  clock skew can't lose changes. A count mismatch afterwards triggers a full listing. Two syncs of
  one server share a run; a failed sync leaves the previous state.
- **Only real changes count.** The incremental filter is inclusive, so every listing repeats the
  newest items; an item whose payload and watch columns are unchanged isn't written or counted.
  A sync that changed nothing doesn't refresh the screens (which would close an open menu).
- **Sync never blocks the UI:** at connect, on foreground after 5 min, every 15 min, and Sync Now
  (a full re-list). After playback the cache gets the new watch state at once (≥ 90 % = watched),
  then that server syncs 3 s later. Opening a title page refetches it.
- **Playlists sync with the library:** fetch entries only for playlists whose `updatedAt`, count
  or duration changed. Edits made here stamp `editedAt`, and an older sync never overwrites them.
  Plex doesn't count a playlist played song by song, so the app records it (`markPlaylistPlayed`).
- **Caps for tvOS's small UserDefaults:** remembered choices keep 400 items and 200 series, least
  recently played dropped first.

## Artwork

- **Views hold stable addresses, not fetch URLs.** `LibraryModel.imageURL` returns
  `orpheum-image:/?server=…&image=…&w=…&h=…` (`ArtworkAddress`). A server's fetch URL holds the
  connection's address and the token, both of which change (local vs remote vs relay, a new
  token, another household user), so it is never a cache key and never stored.
- **`ImagePipeline` caches by address:** decoded images in memory, the server's bytes on disk
  (`Caches/Images`, 512 MB, least recently used dropped first; files named by a hash of the
  address). Only on a miss does it ask the resolver for a source: the download's kept copy, else
  the connected (or connecting) server. It never starts a connection. A cached picture therefore
  shows offline and before the server connects.
- **Failed images retry when a server connects** (`ImageSources.changed()`); images showing
  don't reload.
- **Not in the library database:** the cache there is rebuilt at will, and image bytes would bloat
  the file sync and search use. Signing out empties the image cache.

## Search and filters

- **FTS5 trigram over titles only** (movies, shows, artists, albums, tracks); a show's page lists
  its episodes. Text is folded in Swift (case, diacritics, width), since the system tokenizer
  can't. Every word must match; words under 3 characters must appear in a title or name.
- **Ranking:** exact title, title prefix, all words in title, original title, people, then the
  rest; bm25 (10/8/4/1) within a tier. One query returns the page and `COUNT(*) OVER ()`. All
  takes the best 30 per kind (`pagePerType`), shown in fixed shelf order: Movies, TV Shows,
  Artists, Albums, Tracks.
- **Typing:** results follow a 350 ms pause from 3 characters, 1.5 s for 1–2; Enter searches now.
  A scope change keeps the old results until the new scope's are ready.
- **Filters:** media conditions must hold for one version. Resolution comes from frame size,
  width included (3840×1606 is 4K): 8K ≥ 6000×3600, 4K ≥ 3200×1800, 1080p ≥ 1700×1000, 720p ≥
  1200×700.
- **Benchmarks:** `SEARCH_SCALE=1` (10,000 titles + 90,000 episodes): 2–6 ms typical, 60 ms worst
  ("the") on an M4 Pro. The A15 is about 2–3× slower.

## Playback planning

Details in docs/playback-architecture.md.

- **Conversion happens on the device, not the server:** direct play of the original is the base
  path on any server. Server transcoding is only the bandwidth fallback.
- **The engine is chosen from the file alone**; subtitles never move a file off its engine.
- **The best plan wins:** each playable engine gets a plan, ranked by picture, then Atmos, then
  channels; ties go native → AVPlayer → MPV.
- **Profile 7 converts to 8.1 by default**; the "base layer" setting is a hidden escape hatch.
- **Lossless audio first:** TrueHD/DTS-HD decoded to PCM beats an EAC3 Atmos track.
- **Subtitle modes:** Never, Forced only, Automatically (default: full subtitles when the audio
  isn't in the subtitle language), Always. Within a language: PGS, then text, then VobSub/DVB.
- **Remembered choices** per item and per series, each with a `TrackHint` (ID, language, title,
  codec, channels, forced): the same stream by ID, else the best match in its language. Turning
  subtitles off for a series becomes Forced only. Player choices never change global settings.
- **Session fallback:** an engine that fails to open is excluded and the session re-plans;
  network errors throw at once. A conversion that times out tries no other engine.

## Engines

- **`PlayerAdapter` is main-actor bound.** Every wait has a deadline (`ResumeOnce`: load 30 s,
  conversion 90 s, seek 10 s), and cancelling always ends a wait.
- **Native first** (docs/native-engine.md), then AVPlayer (HLS conversions), then MPV.
- **AVPlayer:** the app draws every subtitle (native rendering suppressed; AVFoundation's
  synthetic "Forced" and on-device transcription tracks filtered out). It can't send headers and
  has no audio delay. Subtitles needing MPV aren't offered on AVPlayer files.
- **MPV:** `keep-open`, `hr-seek`, no automatic sidecars (the app downloads sidecars and adds
  local files, since mpv fetching them blocks its core). `ao` is left unset (`auto` means no
  output). `gpu-context=moltenvk`, `hwdec=videotoolbox`. Its Metal layer has a fixed size in
  display pixels (mpv reads the size once), scaled by `VideoLayout`. Its wakeup callback must be
  a nonisolated function. `stop` and `mpv_terminate_destroy` never wait on mpv from the main
  thread (`MPVTeardown`). Time events are throttled to one per 0.09 s.
- **Output sample rate follows the decoded track** (setting, on by default): the track's rate if
  the device has it, else the same family. Restored 4 s after playback ends, so episode to episode
  doesn't switch the receiver.
- **Audio route on Apple TV/iPhone:** the route's channel count (max 8) feeds the planner; over
  HDMI, AC3/EAC3 count as passthrough. The Mac plans stereo.

## Quality and Auto

- **Ladder** (`StreamQuality`): Original, 20/12/8 Mbps 1080p, 4/2 Mbps 720p, 1 Mbps 480p, only
  below the file's bitrate. Conversions are H.264 SDR: Plex drops DV in a conversion.
- **Auto is the default.** `NetworkEstimates` (per server, across titles) is fed by what engines
  measure, forgotten after 30 min or a network-path change. With no estimate, a speed check reads
  up to 2 s / 8 MB of the file. Start quality: the highest needing ≤ 75 % of the estimate.
- **`AutoQuality`:** step down when the buffer would drain within 90 s or is under 8 s, to the
  highest rung ≤ 70 % of speed. Step up one rung after 5 s of speed ≥ 1.6 × the need, 13 s
  buffered and 10 s since the last switch. The buffer is ignored for 10 s after a seek. In Auto
  one stall over 2 s on a slow link steps down at once.
- **Auto switches seamlessly:** the next stream opens paused on a standby engine at a point
  inside the buffer (`OpenTimes` learns the opening time), both clocks start at one host time,
  and the cut happens on a frame boundary in the display link (`DisplayCutter`). A standby that
  can't get in step is dropped. MPV can't do host-time starts, so switches involving it cut at once.
- **A quality picked by hand restarts in place** like a seek; Auto turns off.
- **The TV keeps its mode during a conversion** (`DisplayModeHold`): the original's DV/HDR
  criteria stay requested, so changing quality never blacks out the TV.

## tvOS display and system integration

- **The TV switches mode on the click:** the expected mode is worked out from the server's
  details and the last measured device (`expectedDisplayMode`) before opening, and the first
  `play()` waits in `DisplaySwitchGate` (1 s for a switch to start, up to 10 s for it, then 0.3 s).
- **Leaving the player fades to black**, gives the TV its mode back while black, then fades out.
- **Now Playing / remote commands** (`NowPlayingCenter`); a toggle within 0.4 s of the last is
  ignored (one press can arrive twice). The screen stays awake while video plays or loads, and
  while music's Now Playing screen shows.
- **Backgrounding or an interruption pauses.** Losing the output pauses on iPhone, not on Apple
  TV (HDMI is rebuilt on every mode switch).
- **Top Shelf:** the app writes `TopShelfSnapshot` and JPEG artwork to the app group; the
  extension never talks to a server. Links are `orpheum://item?…` / `orpheum://play?…`.

## Music

- **Its own engine** (`PlaybackKit/Music`), reusing the native engine's FFmpeg pieces and
  `PlaybackClock`, with one audio renderer. Not AVQueuePlayer: no FLAC/Opus-in-MKV guarantee.
- **Gapless by construction:** FFmpeg removes encoder delay/padding, and `MusicPipeline`
  re-stamps every buffer from a running sample count (1/28,224,000 s timescale), so the next song
  starts on the sample after the last one ends. The next song is opened ahead.
- **`MusicQueue`** (pure): entries have their own IDs; shuffle reorders only what's to come;
  Previous restarts after 3 s; choosing a song in Up Next plays only it (`playNow`).
- **Watch and Listen are two modes** with a hard switch through the launch logo. Nothing from one
  plays in the other. The mode is remembered.
- **Now Playing opens whenever music starts.** It's the presentation screen for parties: centred
  cover over its blurred colours, neighbouring covers each side (a setting), controls that fade
  after 6 s of playing.

## Playlists

- **Refusals are checked locally first** (`Playlist.rejection(for:)`: smart, wrong kind, other
  server, empty title), and the same check greys out picker rows. Plex can't hold a song twice,
  so there's no "add anyway".
- **Reordering** sends the fewest single moves (`PlaylistReorder`).
- **Plex quirks stay in PlexKit:** read a playlist from the list, never `GET /playlists/{id}`
  (it marks it changed); an empty playlist is created with the library root as `uri`; adds over
  100 items are batched; smart-playlist entries get stable IDs `item-<key>`.
- **`PlaylistsModel`** shows edits at once over the server-confirmed base, sends one playlist's
  edits in order, and rolls back a failed edit alone with an alert. Added songs get `local-…`
  stand-in IDs until the server's arrive. Undo re-adds and moves back.

## Downloads

- **iOS and macOS only.** tvOS keeps large files only in Caches, which the system purges.
- **Original quality downloads the part itself** (`Range`, strong `ETag`). **Lower qualities go
  through Plex's download queue**, not the streaming transcoder: the server converts the whole
  file to MP4 first and then serves it with `Range`, so a dropped connection resumes. The
  streaming HLS conversion couldn't resume without stitching segments.
- **Music: one setting, Original or Space Saver.** Space Saver converts lossless songs (FLAC,
  ALAC, WAV, AIFF) to AAC 256 kbps; songs already in a lossy format download as they are. No
  question per download.
- **Video: asked per download, not a setting.** Each title's choices differ, so Download opens a
  popup listing Original and the lower steps for that file (`StreamQuality.choices(forFileBitrate:)`),
  each with its estimated size (the original's from its file, a lower step's from bitrate × length).
  The More menu, the Download menu's Change Quality and context menus open the same popup. One
  sheet on every device, hosted by the shell (`downloadQualityDialogHost`) so a menu item can open
  it. Not a submenu: a submenu inside a menu redraws and loses focus (iOS and macOS). Not
  `confirmationDialog`: on the Mac it shows only three actions, and a choice past the third does
  nothing.
  A show or season asks once for all its episodes, with sizes per hour; an episode already at or
  below the chosen bitrate downloads as the original (`DownloadQuality.effective`), decided once
  its details are read.
- **A conversion is one more stage of the same download:** asked for when the download starts,
  read every 2 s while the server works, and kept in the list by its ID, so a pause or relaunch
  carries on with the same conversion. It counts towards the two-videos/four-songs limit, which
  keeps the server's load bounded. The server's copy is deleted once ours is complete, or when
  the download is removed or fails. A conversion the server no longer has (gone mid-way, or its
  file expired before ours was complete) is asked for again from the start, counting as a
  failed attempt so it can't go round forever.
- **A converted download shows two stages:** "Converting 43%" (the queue item's
  `TranscodeSession.progress`), then "Downloading 61%" (bytes kept over the file's length).
- **Resume from the bytes kept** (`Range: bytes=N-`): converted files have no `ETag`, so system
  resume data alone isn't enough.
- **The saved copy describes the downloaded file**, from the queue item's decision, so the
  planner plans for what is on disk. Its part keeps the original part's ID, which is how the
  local file is found when it plays. A converted file is `.mp4` (`.m4a` for music).
- **Sidecar subtitles are kept beside the download** (`Subtitles/<download>/<stream>.<format>`),
  fetched with its artwork, and played from there in place of the server's, online or not. A
  converted copy still lists them (the conversion doesn't carry them). Embedded subtitles stay
  in an original download; a converted copy loses them, as the server doesn't hand them out on
  their own (`docs/plex-api-notes.md`). Nothing is burned in, and the conversion keeps the
  default audio track: extra tracks would each need their own conversion, and the players can't
  play a separate audio file with the video. The original keeps every track.
- **Its own list, not the cache:** `DownloadStore` (LibraryStore) is a separate database in
  Application Support beside the files. The library cache is rebuilt whenever it's damaged or
  from a newer version; the list says which files are ours, so it never is.
- **Pieces of 128 MB** (`Range` requests in a background `URLSession`), appended to a partial
  file. The list is what counts after a relaunch or crash: bytes past it are cut, a request the
  system still runs is kept, a finished file that vanished becomes a failure to retry.
- **Sorting failures:** no network, or only cellular with cellular off: wait, and carry on when it
  changes. Server errors, and answers that can't be read: retry after 2 s doubling to 5 min,
  failing after 10 in a row (`DL-RETRY`). A server
  that can't be reached is waited for without limit. 404 (`DL-404`), 403 (`DL-403`), no file
  (`DL-NOFILE`), an online extra (`DL-UNSUPPORTED`), a conversion the server couldn't
  make (`DL-CONVERT`), a full or failing disk (waits for space /
  `DL-DISK`) and a vanished file (`DL-MISSING`) are shown in the history with their code.
- **Two videos and four songs at once**, oldest first. A show, season, album or artist expands to
  its episodes or songs, each its own download.
- **One copy per title, at the quality asked for.** Asking for another quality (Change Quality,
  or Download again) stops a download under way; a finished copy plays on until the new one is
  complete, which then replaces it. Asking for the quality already kept does nothing.
- **A downloaded video is a quality step, not a replacement.** Playing is only a choice of source
  per step: Original from the server (or the device, when the original was downloaded), lower
  steps from the server's conversions, and the downloaded step from its file, planned from its
  own description. The quality list (`StreamQuality.playChoices`) ends at the downloaded step,
  marked "(Downloaded)": nothing below it is offered, since it plays without the network. A
  downloaded original is the only step. Without the server, only the downloaded step.
- **The quality setting behaves as without a download:** Auto starts on the best the connection
  carries and moves as usual; the downloaded step needs no bandwidth, so it is Auto's floor (it
  falls back there and never steps down from it), and while it plays Auto judges a climb by the
  server's last measured speed, kept current by `ConnectionWatch`. Without Auto, the original, as
  always; the downloaded step when chosen, or when the server can't be reached.
- **Background connection checks (`ConnectionWatch`):** while the downloaded step plays, nothing
  streams to measure the connection, so a 1 MB download every so often does (after 30 s,
  doubling to every 5 min; at once, starting over, when the device's network changes). Only with
  Auto on and a step above to climb to. Never in Low Data Mode; on cellular only with "Downloads
  over cellular" on, and half as often. A play that started without its server tries it again on
  the same schedule (in any mode); once reached, the server's own details replace the saved ones
  (`PlaybackSession.serverReturned`), so its steps are offered and planned for while the copy
  plays on. A converted copy keeps only the tracks it was made
  with (one audio, no subtitles), so while it plays those are the choices.
- **Local first:** `LibraryModel.playbackBackend` puts a server's downloads in front of it
  (`LocalFirstBackend`): it offers each downloaded video to the session (`localCopy`), plays a
  downloaded original or song from its file in place of the server's, and opens a downloaded title
  from its saved details when the server isn't connected (no waiting for a connection). With the
  server connected, its details win, the media included (a song's excepted: it plays from its file,
  so it is described as that file). Progress of a downloaded title played offline isn't sent yet,
  and isn't warned about.
- **Marked and filtered:** a downloaded title shows a small arrow-in-circle (`DownloadedMark`) on
  its artwork or beside its song title; a show, season, album or artist shows it while it holds
  one. The library's `downloadedIDs` (titles plus their parents) drives the marks, `canPlay` and the
  browse menu's Downloaded toggle (`LibraryFilter.onlyItems`).
- **Without its server, only downloads play:** once a server's connection has failed
  (`.unavailable`, not while it's still connecting), its titles that aren't downloaded are dimmed
  (`Theme.unavailableOpacity`) and turned off in episode lists, Continue Watching and song lists;
  browse posters are dimmed but still open their page. Play on a title's page and Home's hero is
  disabled for the same titles (and the trailer with the server). Starting music leaves those songs out of the
  queue, starting at the first that can play when the one chosen can't.
- **Artwork is kept with the download** (`Downloads/Artwork/`, one file per image shared by
  every title showing it): poster/still/cover, show poster or album cover, backdrop and logo, at
  one generous size each. The image cache in Caches can drop them; these go only when no download
  in progress or finished shows them. Fetched when the download starts and again when it
  finishes if missing; a picture that can't be fetched never fails the download.
- **Network changes check every server again:** with no network left, every server is
  unavailable at once (only downloads play). Any other change (Wi-Fi to cellular, a VPN, the
  network back) waits a second to settle, then connects to every server again: one answering at
  another address carries on there, one no longer answering becomes unavailable, one back comes
  online. A connected server stays in use, and shown online, until its answer, so nothing dims and
  lights up again. Coming back to the app retries the servers that were unavailable.
- **Downloads belong to the signed-in user:** signing out or switching household user deletes
  them (the next library waits for that), like the library cache.

## UI conventions

- **One adaptive design:** `Metrics` (`.tv`, `.regular`, `.compact`) picked from the window width
  (tvOS is always `.tv`). Platform differences are input and chrome only.
- **Liquid Glass, the system's:** `.buttonStyle(.glass)`, `glassEffect` for surfaces, no glass in
  glass, and the system's adaptive foreground on glass. Before OS 26, system materials.
- **Amber (`#F2A516`) is for primary buttons only** (Play: white, amber when focused). Tabs are
  never amber; a focused tab gets a glass fill and the white ring.
- **No system bars:** pushed pages draw one glass back button; top bars hide on scroll
  (`ScrollShade`). Pages that scroll must add `.reportsScrollOffset()`. Pages start below the
  floating bars via `pageTopInset`.
- **Settings are always a page**, styled like the system's per platform. Apple TV choices open our
  own checkmark page (the system picker came up blank when pushed).
- **Mac list rows are buttons** (`RouteLink(isRow: true)`): `NavigationLink` rows stay selected.
- **Focus moves by position** on Apple TV; a chosen tab keeps focus.
- **Context menus on cards lift a still copy** (`stillPreviewMenu`): iOS shows it mid-screen with
  the menu below. With the system's own preview the menu can open near the top edge, where iOS
  holds touches for the status bar, and a tap on its first item was dropped. Tiles have no press
  effect of their own; the menu animates the lift.
- **Back takes one step** (layer, then controls, then the player); two quick Backs leave.
- **Player redraws are kept small:** the scrub position, subtitles and times are their own
  observable views; the shell goes to opacity 0 behind the player; no offscreen-pass effects
  (shadows) on anything on screen during playback.
- **The player never hangs:** Back cancels the load, and a watchdog takes the player down after
  12 s whatever is pending. Failed track/quality changes show an alert with Try Again.
- **The iPhone player is landscape only** (`landscapeOnPhone`, `OrientationLock`): it turns the
  screen on opening and turns it back to portrait on closing. iPad keeps every orientation (it may share the screen).

## Testing

- **Swift Testing everywhere**; tests run on macOS, tvOS/iOS are build-only.
- **Canonical fixtures** (`Fixtures/canonical/*.json`): MediaCore models every recorded Plex
  response must map to, so other packages never parse server JSON. A new backend maps to the
  same files.
- **A plain test run needs no server and no sign-in.** Server suites run against PlexKit's
  `FakePlexServer` (`PlexKitTestSupport`): plex.tv and a media server behind a `URLProtocol`,
  answering with the recorded fixtures and the verified behaviour in `docs/plex-api-notes.md`
  (paging, filters, the artist-children gap, playlists, watch state), so PlexKit's real requests
  and decoding run. Being signed in to the Debug app no longer turns live tests on: they would
  make the suite depend on one server's contents and reachability. The same checks run against
  the real account too with `PLEX_TEST_LIVE=1` (or any other live flag: `PLEX_TEST_PLAYBACK`,
  `PLEX_TEST_TRANSCODE`, `PLEX_TEST_MUTATIONS`, `RECORD`, `RECORD_CLIPS`, or `PLEX_TEST_TOKEN`).
  Transcoding and conversions are live-only; the fake doesn't simulate them.
- **Tests don't stream video from the server.** Live playback suites need `PLEX_TEST_PLAYBACK=1`.
  What only real files show is covered by half-second clips in `Fixtures/clips` (git-ignored, cut
  with `RECORD_CLIPS=1`).
- **No visible windows:** tests that need a layer in a window use `OffscreenWindow`.
- **The fixture scrubber** (`RECORD=1`) removes tokens, identifiers, names, emails, IPs, paths and
  certificate hashes with stable placeholders. Catalogue IDs are kept.
