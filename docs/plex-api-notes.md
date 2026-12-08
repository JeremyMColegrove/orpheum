# Plex API notes

Verified behaviour of the Plex endpoints we use, and every difference from Section 6 of the brief.
Fixtures live in `Fixtures/plex/`. To re-record: sign in with the Debug Mac app once, then run
`RECORD=1 swift test --package-path Packages/PlexKit --filter PlexIntegrationTests`.

## plex.tv account endpoints

Verified against plex.tv.

### `POST https://plex.tv/api/v2/pins`: create a sign-in PIN
- **Difference from the brief:** the brief says `?strong=true`. That returns a **25-character** code (`pin-created-strong.json`) meant for the app.plex.tv web sign-in, which plex.tv/link does not accept. For link-code sign-in we send **`strong=false`**, which returns a 4-character code such as `V8XB` (`pin-created.json`).
- HTTP **201**. Fields we use: `id` (int), `code`, `expiresAt` (ISO 8601, e.g. `2026-11-27T04:17:56Z`), `authToken` (`null` until linked).
- **Prefilled link:** the `qr` image (`/api/v2/pins/qr/{code}`) encodes `https://www.plex.tv/link/?pin={code}`, plex.tv/link with the code filled in. The app draws its own QR code of that URL (TV) and opens it in the browser (Mac, iPhone).
- Other fields present: `product`, `trusted`, `qr` (a QR image URL for the code), `clientIdentifier`, `expiresIn` (seconds: **900** for short codes, 1800 for strong), `createdAt`, `newRegistration`.
- **Privacy:** the response includes a `location` object with city, postal code and coordinates. Fixtures must remove it.

### `GET https://plex.tv/api/v2/pins/{id}`: poll a PIN
- HTTP 200, same shape as create; `authToken` becomes a string once the user links the code (`pin-pending.json`).
- **A PIN can only be polled with the same `X-Plex-Client-Identifier` that created it.** A different identifier gets 404. So the client identifier must be generated once and stored, as the brief says.
- Expired or unknown PIN: HTTP **404**, body `{"errors":[{"code":1020,"message":"Code not found or expired","status":404}]}` (`pin-not-found.json`).

### `GET https://plex.tv/api/v2/user`: the signed-in account
- Invalid token: HTTP **401**, body `{"errors":[{"code":1001,"message":"User could not be authenticated","status":401}]}` (`user-unauthorized.json`).
- Verified (`user.json`). `PlexUser` decodes `id` (int), `uuid`, `username`, `title`, `thumb`; all present as expected. `title` equals `friendlyName`.
- Also present and possibly useful later: `roles` (contains `"plexpass"`), `subscription.active`/`plan`, `home`/`homeAdmin`/`homeSize`/`maxHomeSize` (Plex Home), `profile.defaultAudioLanguage`/`defaultSubtitleLanguage`/`autoSelectSubtitle` (default track choices), `protected`, `twoFactorEnabled`.
- **Privacy:** the response contains `services` (third-party endpoints with per-account tokens and one plaintext `secret`), `email` and billing identifiers. The scrubber drops `services` and redacts `secret`, `email` and `paymentNotificationId`.

### Error bodies
plex.tv errors use `{"errors":[{"code", "message", "status"}]}`. PlexKit maps by HTTP status (401 → `unauthorized`, 404 → `notFound`, other → `http(status:)`); the body's `code` isn't needed yet.

### `GET https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1`: servers and connections
Verified (`resources.json`, one owned server, Plex Media Server 1.43.6 in Docker).
- A JSON **array** of devices. Server entries have `provides: "server"` (a comma-separated string, not an array), `owned` (bool), `accessToken` (per-server token), `clientIdentifier` (the server's machine identifier), `name`, `productVersion`, `presence`, `httpsRequired`, `publicAddressMatches`, `relay`, `dnsRebindingProtection`, `natLoopbackSupported`, `ownerId` (null when owned), `sourceTitle` (null when owned).
- `connections[]`: `protocol`, `address`, `port`, `uri`, `local` (bool), `relay` (bool), `IPv6` (bool). Matches the brief.
- **Remote connections can be a custom domain** (e.g. a reverse proxy on port 443), not only `*.plex.direct`. Follow `uri` exactly as returned (brief §6). The scrubber replaces such hostnames with `host-N.example.com`.
- Local connection seen as `https://<dashed-ip>.<hash>.plex.direct:32400` with `local: true`.
- No relay connection was returned for this server, even with `includeRelay=1`.

## Server endpoints

Verified against the owner's Plex Media Server 1.43.6 (Docker), through its remote connection.
Fixtures in `Fixtures/plex/server/`. Re-record with
`RECORD=1 swift test --package-path Packages/PlexKit --filter PlexServerIntegrationTests`.

### Connections and `/identity`
- `GET {connection}/identity` works **without a token**: `{"MediaContainer":{"machineIdentifier","version","claimed","apiVersion","size"}}` (`identity.json`). `ServerConnector` uses it to probe, and requires `machineIdentifier` to match the server's `clientIdentifier` from resources.
- **The advertised local connection was unreachable** from a Mac on the same network. The server runs in Docker and advertises its container-network address (192.168.112.x), while the LAN is 192.168.8.x. Fix on the server: add the host's LAN URL under Settings → Network → Custom server access URLs, or use host networking. The remote custom-domain connection answered in ~30 ms. So local connections are probed like any other, with a 3 s timeout, and never assumed to work. Cost: when local is dead, connecting waits for that timeout. (Remembering the last working connection was judged not worth it: the connector gives other probes only 300 ms after the first remote answer.)

### `GET /library/sections`: libraries
`MediaContainer.Directory[]`: `key` (**string**, e.g. "2"), `type` (`movie`, `show`, `artist`, …), `title`, `updatedAt` (Unix seconds), `uuid`, `Location[]{id, path}` (`sections.json`).

### `GET /library/sections/{key}/all`: items
- `type` = 1 movie, 2 show, 4 episode, 8 artist (others per the brief, not yet exercised).
- **Paging:** `X-Plex-Container-Start` / `X-Plex-Container-Size` work as **query parameters or headers**. The response has `size`, `totalSize`, `offset`. We always send both Start and Size.
- **Incremental filter:** `updatedAt>=<unix seconds>` (URL-encoded `updatedAt%3E=`) is **inclusive**; `updatedAt>>=` is strictly greater; `updatedAt>` alone is **HTTP 400**. **Unknown filter fields are silently ignored** (`bogusField>>=1` returns everything), so the exact name is pinned by a unit test, and an integration test checks that a future timestamp returns nothing.
- **Watching doesn't change `updatedAt`** (verified: an item scrobbled after its last update has `lastViewedAt` > `updatedAt`). `lastViewedAt>=<seconds>` works as a filter (a future value returns nothing). So incremental listings run twice, once per field, and PlexKit merges them. **Unverified:** whether timeline updates (resume position) or `unscrobble` change `lastViewedAt`; the daily full re-list catches those regardless.
- **Counting:** `X-Plex-Container-Size=0` returns no items but still `totalSize`, which `itemCount` uses; sync compares it with the cache to notice deletions.
- **`type` per section:** a show section lists `type=3` (seasons, 59) and `type=4` (episodes, 994) directly; an artist section lists `type=9` (albums) and `type=10` (tracks). Tracks carry `Media[]`, `parentRatingKey`, `grandparentRatingKey`; albums carry `parentRatingKey`. Artists have no `leafCount` in listings.
- **HDR in listings:** listing `Media[]` has no dynamic-range field, and listings have no streams. The section's `/filters` lists boolean filters **`hdr`, `dovi`, `hdr10plus` and `atmos`**, and they work on `/all` (verified, also combined with `updatedAt>=`): on the owner's server `dovi=1` matched the 10 DV movies, `hdr10plus=1` 4, and `hdr=1` 13 movies, which **includes DV profile 8 but not profile 5** (profile 5 has no HDR10 base layer). `hdr=1` with `type=2` also matches shows. PlexKit runs `dovi`, `hdr10plus` and `hdr` listings (movies and episodes only) and marks versions: DV (no profile) > HDR10+ > HDR10 > SDR. The filters match an item, not a version, so every version of a matched item gets the value; detail has the exact per-version range. HLG files would show as HDR10 (none to test). `includeFields=ratingKey` is **ignored** (full metadata comes back), so these listings cost as much as normal pages, but only HDR items are in them.
- **Atmos in listings:** `Media.audioProfile` is present in listings (`dolby truehd + dolby atmos`, `dolby digital plus + dolby atmos`), so `MediaVersion.isAtmos` needs no extra request.
- Listing items include `Media[]` → `Part[]` (with `key`, `file`, `size`, `container`) and tag arrays `Genre`, `Country`, `Collection`, `Director`, `Writer`, `Role` (top few only), but **no `Stream[]`**; that needs the detail call. **`Guid[]` (imdb/tmdb/tvdb) needs `includeGuids=1`** (verified on movie and show listings and on season and episode `children`); without it only the item's own `plex://` `guid` is present. PlexKit always sends it, because cross-server (and cross-backend) matching uses those IDs.
- Movies also carry `Image[]`, `UltraBlurColors{topLeft,…}` (hex colours, used for ambient backdrops), `chapterSource`, `primaryExtraKey` (trailer).

### `GET /library/metadata/{ratingKey}?includeMarkers=1&includeChapters=1`: detail
- Parameter names confirmed. Adds `Marker[]`, `Chapter[]`, full `Role[]` (86 for one movie, with `role` = character name and absolute `thumb` URLs on metadata-static.plex.tv), `Guid[]{id}` (`imdb://…`, `tmdb://…`, `tvdb://…`), `Rating[]`, `Producer[]`, `CommonSenseMedia`.
- `Marker`: `type`, `startTimeOffset`, `endTimeOffset` (ms), `id`, `Attributes`; credits also have `final` (bool). **Intro markers verified:** 58 of 60 sampled episodes have one (`detail-episode-intro.json`), and all have credits. `commercial` is mapped but unverified.
- `Chapter`: `id`, `index`, `startTimeOffset`, `endTimeOffset`, `thumb`, `filter`. **No file on the server has named chapters.** At the owner's request, `Chapter.title` is mapped from Plex's `tag` (community-documented); it is unverified until a file with named chapters is added. The player doesn't rely on it: the engines read the names from the file itself (`PlayerAdapter.chapters`, decisions.md "tvOS player fixes"), since the server's chapters (`chapterSource` "media") come without them.
- `Stream`: `id`, `streamType` (1 video, 2 audio, 3 subtitle), `codec`, `index`, `language`, `languageCode` (ISO 639-2), `languageTag` (BCP 47), `displayTitle`, `extendedDisplayTitle`, `default`, `selected`, plus video `bitDepth`, `colorPrimaries`, `colorTrc`, `profile` and audio `channels`, `audioChannelLayout`.
- **Sidecar subtitles** appear as subtitle streams with `key` (`/library/streams/{id}`), `format` (e.g. `srt`), **no `index`**, and "External" in `extendedDisplayTitle`. Downloading `key` with the token returns the file (served as `text/html` even for SRT).
- **HDR and Dolby Vision (verified on 21 DV files and 3 HDR10 files):** video streams carry `DOVIPresent`, `DOVIProfile` (5, 7 and 8 seen), `DOVILevel`, `DOVIBLCompatID` (0 for P5, 1 for P8.1, 6 for P7), `DOVIBLPresent`, `DOVIELPresent` (true for P7 with an enhancement layer), `DOVIRPUPresent`, `DOVIVersion`; `HDR10PlusPresent: true` on HDR10+ files; `colorTrc` `smpte2084` for HDR10 (absent on DV P5); plus `codecID`, `colorSpace`, `colorRange`, `frameRate`, `width`/`height`, `chromaSubsampling`, `level`. Fixtures: `detail-dv-p8-hdr10plus-mp4.json`, `detail-dv-p5-mkv.json`, `detail-dv-p7-truehd-atmos.json`, `detail-hdr10.json`.
- **`codecID` is the sample-entry tag:** an HDR10+/DV P8 **MP4** on the server is tagged **`hev1`**, not `hvc1`. Under the brief's rule that file goes to MPV, not AVPlayer.
- **Atmos** is reported only in text: the audio stream's `profile` (and `Media.audioProfile`) reads `dolby digital plus + dolby atmos` or `dolby truehd + dolby atmos`. There's no boolean field.
- Audio streams also have `samplingRate`, `bitrate`, loudness data (`loudness`, `lra`, `peak`, `gainOffset`), and sometimes **`title`** (e.g. "Surround 7.1"): verified.
- `Media.optimizedForStreaming` is an int (`0`) but `Part.optimizedForStreaming` is a bool (`false`). Not modelled; keep it that way or decode leniently.
- **Not seen yet; mapped as optional:** `forced` on subtitle streams.

### `GET /library/metadata/{ratingKey}/children?includeGuids=1`
Show → seasons (`type: season`, `index`, `parentRatingKey`); season → episodes (`index`, `parentIndex`, `grandparentRatingKey`, `grandparentTitle`). Verified.

**Artist → albums is unreliable:** for 38 of 85 artists on the owner's server, `children` left albums out (34 returned `size: 0`, 4 returned only some), although every missing album's `parentRatingKey` is that artist. The empty container still carries `viewGroup: "album"` and `librarySectionID`. `GET /library/sections/{id}/all?type=9&artist.id={ratingKey}` returns them all, so `PlexServerAPI.children(of:)` uses it whenever the container's `viewGroup` is `album`. Album → tracks via `children` matched the library listing for all 94 albums.

### Images: `GET /photo/:/transcode?width=&height=&minSize=1&upscale=1&url={path}`
Returns `image/jpeg`. The token goes in the query (`X-Plex-Token`) so image loaders can use the URL directly. Cast photos are absolute URLs on plex.tv and are used unchanged, **without** our token.

### Direct play: `{part.key}?X-Plex-Token=…`
Byte ranges work (HTTP 206) with the token in either the header or the query; players get the query form.

### Auth
Server requests without a token get **401**.

### Progress: `/:/timeline`, `/:/scrobble`, `/:/unscrobble`
**Verified** on one movie (with the owner's approval), using the parameters from the brief: `timeline` with `state=playing` then `stopped` and `time` in ms sets `viewOffset` (read back within 2 s); `scrobble` marks watched; `unscrobble` clears it. Side effects: **unscrobble resets `viewCount` to 0** (a later scrobble gives 1, not the old count), and each scrobble adds a play-history entry. Re-run with
`PLEX_TEST_MUTATIONS=1 PLEX_TEST_ITEM=<ratingKey> swift test --package-path Packages/PlexKit --filter PlexProgressIntegrationTests`.

## Not yet verified

- **Remote-streaming refusal (`remoteStreamingNotAllowed`)**: not reproducible here, because the owner has a lifetime Plex Pass. **Assumed:** HTTP 403 on a non-local connection, detected by a one-byte pre-flight request in `playbackSource(for:)` before playback. The pre-flight reads only the status (`URLSession.bytes`, then cancel), so a server or proxy that ignores `Range` can't make us download the file. Revisit when someone hits it.

## Transcoding, Home users, thumbnails (all checked live)

- `Part.indexes` = "sd" when preview thumbnails exist; `GET /library/parts/{partID}/indexes/sd` → BIF (magic `89 42 49 46 0D 0A 1A 0A`, LE index at byte 64, JPEGs). None of the recorded fixtures have `indexes`.
- `GET https://plex.tv/api/v2/home/users` (call verified; the owner's account has no Home members, so the member fields are still unverified) → `{ users: [{ id, uuid, title, username, friendlyName, thumb, admin, restricted, protected }] }`.
- `POST https://plex.tv/api/v2/home/users/{uuid}/switch?pin=1234` → the user with `authToken`. Wrong PIN assumed 401/403.
- **Transcoding VERIFIED (PMS 1.43.6):** decision, `start.m3u8` (master → one variant playlist of 5 s `.ts` segments covering the whole file), seeking, `offset` and `stop` (the session leaves `/transcode/sessions`). **Plex answers HTTP 400 (an HTML "Bad Request" page) to every decision/start request from a client it has no profile for** (an unknown product on "macOS"); `X-Plex-Client-Profile-Name=Generic` fixes it without pretending to be another app (sending Product "Plex Web" / Platform "Chrome" also works). With `offset=N` the playlist still spans the whole file (player time = file time); conversion starts at N, and segments before it are empty. Opening took 2–7 s on a free link and up to 25 s while two other streams shared the server's upload.
- `GET /video/:/transcode/universal/decision` and `/start.m3u8` with `path=/library/metadata/{key}`, `mediaIndex`, `partIndex`, `protocol=hls`, `fastSeek=1`, `directPlay=0`, `directStream=1`, `directStreamAudio=1`, `maxVideoBitrate` (kbps), `videoResolution=WxH`, `audioStreamID`, `subtitleStreamID` + `subtitles=burn|none`, `session` / `X-Plex-Session-Identifier`, client identity, `X-Plex-Client-Profile-Extra=add-transcode-target(...h264 mpegts hls...)`. Stop: `/video/:/transcode/universal/stop?session=`. To verify: whether `audioStreamID`/`subtitleStreamID` in the query are honoured without a `PUT /library/parts/{id}` (that PUT would change the user's saved stream choice on the server: avoided).

## Accessibility track flags

- **`hearingImpaired: true`** on subtitle streams marks SDH/CC. Verified in recorded responses (`server/episode-detail.json`, `server/detail-hdr10.json`: SRT sidecars titled "English SDH"). Mapped to `MediaStream.hearingImpaired`; absent means unknown, and `MediaStream.isSDH` then reads the track name.
- **Audio description:** no Plex flag seen yet. Plex is said to send `visualImpaired` on audio streams, but no recorded response has one, so it isn't decoded. `MediaStream.describesVideo` reads the track name ("Audio Description", "Descriptive"…). Record a file with an AD track and check for the field before relying on it.

## Music playback

- Songs play like any part: direct play of `Media[].Part[].key` (track listings carry `Media[]`), with the same one-byte pre-flight.
- `/:/timeline` is sent for tracks exactly as for video (`ratingKey`, `key`, `state`, `time`, `duration`); a song played to its end is reported `stopped` at its full duration. **Unverified:** that Plex counts this as a play for tracks (`viewCount`, `lastViewedAt`) and shows the session in its dashboard as music; no `type=music` or play-queue parameters are sent.
- Track `thumb`: the cover is taken from the track's own `thumb` (assumed to be its album's), else the artist's; to check on the owner's library.

## Playlists

Probed live on the owner's PMS 1.43.6 with curl and the Debug app's token, then re-verified
through PlexKit (`PlexPlaylistAPI`): read-only with
`PLEX_TEST_LIVE=1 swift test --package-path Packages/PlexKit --filter PlexPlaylistReadIntegrationTests` (RECORD=1
records `server/playlists.json`, `server/playlist-items.json`), and the whole lifecycle with
`PLEX_TEST_MUTATIONS=1 swift test --package-path Packages/PlexKit --filter PlexPlaylistMutationIntegrationTests`
(throwaway playlists, deleted afterwards). PlexKit sends `uri` with `:`, `/` and `,` unencoded;
Plex reads it the same as fully encoded (verified by the lifecycle test). Every write went to
throwaway playlists ("Orpheum probe — delete me"), which were deleted afterwards; the owner's own
playlists were only read. `{mid}` is the server's `machineIdentifier`. Full CRUD works with the
owner's token. Item URIs always have the form
`server://{mid}/com.plexapp.plugins.library/library/metadata/{ratingKey}[,{ratingKey}…]`.

### Read
- **`GET /playlists`**: `MediaContainer.Metadata[]` with `ratingKey`, `key` (`/playlists/{id}/items`),
  `title`, `summary`, `smart` (bool), `playlistType` (`audio` | `video` | `photo`), `composite`
  (`/playlists/{id}/composite/{updatedAt}`), `leafCount`, `duration` (ms), `addedAt`, `updatedAt`,
  `viewCount`, `lastViewedAt`, and `thumb`/`art`/`Image[]` only when a custom poster was set.
  Smart playlists also have `content` (their rules, below) and `icon: "playlist://image.smart"`.
  `?playlistType=video` and `?smart=1` filter (both verified, 0 results on this server). No ETag;
  `cache-control: no-cache`. The owner's server has 5 plain audio playlists, no smart or video.
- **`GET /playlists/{id}/items`**: the entries, each a full library item (tracks with `Media[]`, so
  they direct-play like any track; movies/episodes with `viewOffset`), plus **`playlistItemID`**
  (int), the handle for move and remove. Paging with `X-Plex-Container-Start`/`Size` works and gives
  `totalSize`. Tracks carry `viewCount` and `skipCount`.
- **Don't call `GET /playlists/{id}`.** It returns the same fields as the list, but **reading it
  bumps the playlist's `updatedAt` and its composite URL** (verified three times on "Latino"; the
  list, items and composite reads don't). It would make every playlist look changed to sync and
  defeat image caching. Read one playlist's fields from `GET /playlists` instead.
- **Cover:** `GET {composite}` (or through `/photo/:/transcode?url=`) returns a JPEG mosaic of the
  first items. The URL changes with every edit, so it caches well keyed by URL. A custom poster
  (`thumb`) takes priority when present.

### Create: `POST /playlists?type=audio|video&title=…&smart=0&uri=…`
- Returns the new playlist (`ratingKey` etc.) in `Metadata[0]`, HTTP 200.
- **`uri` is required**: without it, HTTP 400. For an **empty** playlist send the library root,
  `uri=server://{mid}/com.plexapp.plugins.library` (verified: `leafCount` 0).
- Video playlists take movies and episodes together; a season key expands to its episodes.

### Add: `PUT /playlists/{id}/items?uri=…`
- Response has `leafCountAdded` and `leafCountRequested`.
- Containers expand: an **album** key adds its tracks, an **artist** key all the artist's tracks
  (2 of 2), a **season** its episodes.
- **Duplicates are silently skipped** (`leafCountAdded: 0`, HTTP 200): a song can be in a Plex
  playlist only once. (`MusicQueue` allows a song twice; playlists can't.)
- **Unknown ratingKey:** HTTP 200 with `leafCountRequested: 0`. Check the counts, not the status.
- **Wrong kind** (a movie into an audio playlist, a track into a video one): HTTP **400**.
- Appends at the end. There's no position parameter; add, then move.

### Reorder: `PUT /playlists/{id}/items/{playlistItemID}/move?after={playlistItemID}`
- Places the entry right after `after`. **Without `after` it moves to the top.** `after=0` is
  silently ignored (no move). HTTP 200.

### Remove: `DELETE /playlists/{id}/items/{playlistItemID}`
- HTTP 200; an already-removed entry gives 404. **Clear all:** `DELETE /playlists/{id}/items`.

### Rename / describe: `PUT /playlists/{id}?title=…&summary=…`
- HTTP 200. Both fields optional.

### Custom poster: `POST /library/metadata/{id}/posters` with the raw JPEG as the body
- HTTP 200; the playlist then has `thumb`. Verified on a test playlist.

### Delete: `DELETE /playlists/{id}`
- HTTP **204**; again or a later GET, 404.

### Change tracking
- **Every edit bumps the playlist's `updatedAt`** (add, move, remove, clear, rename, rules), and
  `duration`/`leafCount` follow. So sync can list `GET /playlists` and refetch items only where
  `updatedAt` changed (and drop playlists that disappeared).
- **Smart playlists** change when the library or play counts change, without (presumably) touching
  `updatedAt`: refetch their items whenever one is opened. Unverified.

### Smart playlists
- Create with `smart=1` and `uri=server://{mid}/com.plexapp.plugins.library/library/sections/{section}/all?type=10&{filters}&sort=…&limit=…`.
  Verified with `viewCount>>=5&sort=viewCount:desc&limit=10` (10 songs, top played first).
- The rules come back in `content` as `library://x/directory/{percent-encoded section query}`.
- **`PUT /playlists/{id}/items?uri=…` replaces the rules** (verified: `limit=10` → 3).
- Items have **no `playlistItemID`**; move and remove answer 404. Smart playlists are edited by
  their rules only.
- Filters use the same syntax as section listings (`>>=`, `<<=`, `=`, `!=`); a rule editor would
  read the section's `/filters`, `/sorts` and field types. Not explored further.

### Not verified
- **Other users:** playlists belong to the account whose token is used. Home users and friends
  (shared servers) presumably see and edit only their own. No second account to test with.
- Photo playlists; `POST /playQueues?playlistID=` (not needed: `MusicQueue` is our own).
- Whether a custom poster can be removed again from outside Plex Web.

## Downloads

All verified on PMS 1.43.6 (Linux, Plex Pass, hardware conversion), as the server owner, with
the token in the `X-Plex-Token` header. The server root reports `sync`, `allowSync` and
`offlineTranscode`; `ownerFeatures` includes `sync`.

### Original files: `GET {part.key}`
- `Range` works (206, `Accept-Ranges: bytes`), and the response carries a strong `ETag` and
  `Last-Modified`, so `URLSession` resume data and our own `Range: bytes=N-` both resume.
  `HEAD` gives `Content-Length`, which matches the part's `size`.

### Converted files: the download queue
The server converts the whole file first; the finished file is then a plain download.
- **`POST /downloadQueue`** → `{ DownloadQueue: [{ id, owner, clientIdentifier, itemCount, status }] }`.
  One queue per `X-Plex-Client-Identifier`: posting again returns the same queue (no duplicate).
  The queue's `status` reads `deciding` while items are in it and `done` when empty.
  `GET /downloadQueue` (no id) is **403**; `GET /downloadQueue/{q}` works.
- **`POST /downloadQueue/{q}/add?keys=/library/metadata/{ratingKey}&…`** with the transcoder's
  query (`mediaIndex`, `partIndex`, `protocol=http`, `directPlay=0`, `directStream=1`,
  `directStreamAudio=1`, `maxVideoBitrate`, `videoResolution`, `videoQuality=100`,
  `subtitles=none`, `X-Plex-Client-Profile-Name=Generic`, `X-Plex-Client-Profile-Extra`)
  → `{ AddedQueueItems: [{ key, id }] }`. **`keys` must be the full metadata path**: a bare
  `ratingKey` is accepted but the item fails with `decisionError` 2004 ("Could not construct
  decision request"), the same as an item that doesn't exist.
  - Video profile: `add-transcode-target(type=videoProfile&context=static&protocol=http&container=mp4&videoCodec=h264&audioCodec=…)`.
  - Music profile: `add-transcode-target(type=musicProfile&context=static&protocol=http&container=mp4&audioCodec=aac)`
    with `musicBitrate` (kbps) and `directStream=0`: ALAC → AAC 256 gave 241 kbps, 44.1 kHz stereo,
    `.mp4` (an `m4a`), in about 5 s for a 5-minute song.
- **`GET /downloadQueue/{q}/items`** and **`/items/{id}`** → `DownloadQueueItem { id, queueId,
  key, status, error?, DecisionResult, TranscodeSession? }`. Statuses seen: `processing` →
  `available`, or `error` (with `error: "decisionError"` and the decision codes). While
  converting, `TranscodeSession` has `progress` (0–100), `size` (bytes so far), `speed`
  (× realtime), `remaining` (seconds) and the chosen codecs. Several items convert at once.
- **`GET /downloadQueue/{q}/item/{id}/media`** (singular `item`; `items/…/media` is 404): the
  file, `application/octet-stream`, `Content-Disposition: attachment; filename="{id}.mp4"`.
  **503 while still converting.** When `available`: `Range` works (206 with `Content-Range`),
  pieces joined byte-for-byte equal the whole file, `HEAD` gives the length. **No `ETag`**, only
  `Last-Modified`: resume with our own `Range` from the bytes kept, not only resume data.
  The MP4 is fast-start (`moov` first).
- **`GET /downloadQueue/{q}/item/{id}/decision`**: the converted file's own description
  (`Metadata[0].Media[0]`: container, codecs, bitrate, width/height, `Part.Stream[]` with
  `decision`) plus `allowSync`. It matched ffprobe on all three files: use it as the saved
  copy's `MediaVersion` rather than the original's.
- **The decision's IDs are strings** (`"id": "6773"` on `Media`, `Part` and `Stream`), unlike the
  library's numbers, and its `Part` has **no `key`**. ALAC → AAC 256 (43 s song): `Media` reported
  `container: mp4`, `audioCodec: aac`, `bitrate: 243`; the stream `decision: transcode`.
  `DecisionResult` is on every item, also a successful one ("Direct play not available;
  Conversion OK.", 1001): only `status` says whether it failed. A short song read `available`
  at the first look, without a `processing` phase seen.
- **A movie's decision carries the title's own fields in other shapes** than the library's:
  `UltraBlurColors` is a list of one object (the library: an object), `librarySectionID` a
  string. Read only `Media` from it. Checked on a 15-minute film to 720p: mp4, h264, aac,
  1280×720, 3538 kbps.
- **`DELETE /downloadQueue/{q}/items/{id}`** → 204; the item then answers 404, as does an ID that
  never existed. Mid-conversion it stops the conversion
  (`/transcode/sessions` empties); afterwards the file is gone (`media` → 404).
- **`POST /downloadQueue/{q}/items/{id}/restart`** → 204; the item goes back to `processing`.
- **Quality:** `maxVideoBitrate=4000&videoResolution=1280x720` gave 1280×720 at 3.5 Mbps.
  `maxVideoBitrate=2000&videoResolution=1280x720` gave **720×404** at 1.5 Mbps: Plex picks a
  lower resolution than asked for at low bitrates. With `audioCodec=aac,ac3,eac3` listed the
  audio became AAC stereo (as with streaming, AAC wins whenever it is listed).
- **Subtitles for keeping:** a sidecar's `key` (`/library/streams/{id}`) returns the file itself
  (SRT text, the same with or without `format=srt`). An **embedded** subtitle stream (no `key`)
  answers **501** at `/library/streams/{id}`, with or without `format=srt`: the server doesn't
  hand embedded tracks out on their own.

### Not verified
- How long an `available` file stays on the server, and the `expired` status said to follow.
- Downloads by Home users and friends: `allowSync` on a shared server, and whether a non-Plex
  Pass owner's server allows them. Only the owner's account was available.
- `audioStreamID`/`subtitleStreamID` in the add query (not needed: conversions keep the default
  audio and burn in nothing), and whether
  `audioCodec=eac3` alone keeps 5.1 in a download as it does for streaming.
