# Playback architecture: planner + engines

Video quality is the product. This document splits playback into **one place that decides** and
**engines that carry out the decision**. The engine internals are in `docs/native-engine.md`.

```
 MediaCore facts ─┐   (Plex metadata: provisional)
 Probed facts ────┤   (the file's own headers: confirmed)
 Device caps ─────┤
 Output caps ─────┼──▶  PlaybackPlanner.plan(...)  ──▶  PlaybackPlan  ──▶  engine applies it
 Preferences ─────┤        (pure, no I/O)                  │                 (Native / MPV / AVPlayer)
 Track choices ───┘                                        └──▶ stats overlay, badges, logs
```

## Why the conversion happens in the app, not on the server

The app is for other people's servers too, and their hardware, Plex version and settings are unknown
(a low-power NAS, an old Plex build, transcoding turned off). So:

- **Direct play is the base path:** the server only sends the file's bytes, which every server can
  do. Everything quality-related (Dolby Vision conversion, audio, subtitles) runs on the Apple device,
  which we know and can test. The result is the same picture on every server.
- **Server conversion (Plex Direct Stream/transcode) is only the bandwidth fallback** (quality
  step-down), where losing DV is acceptable and is shown in a note.
- **Native sample-buffer engine rather than in-app remux to HLS for AVPlayer:** the DV work is the
  same either way, but HLS on Apple can't carry TrueHD/DTS losslessly, and AVPlayer's HLS errors are
  vague. One pipeline that we control, keeping lossless audio, is better than two.

## 1. New package: `PlaybackPlanner`

- Depends on **MediaCore only**. No AVFoundation, VideoToolbox, libmpv or FFmpeg (lint-enforced like
  the other boundaries). So every decision is a pure function, and tests run in milliseconds.
- `PlaybackKit` depends on it: engines take a `PlaybackPlan`, not raw media facts.
- `AppCore` owns the flow: gather inputs, plan, hand the plan to the engine, re-plan on events.

### API

`PlaybackPlanner.plan(_ facts: MediaFacts, environment: PlaybackEnvironment, preferences: PlaybackPreferences,
choice: TrackSelection) -> PlaybackPlan`, in `Packages/PlaybackPlanner`.

| Input | Contents |
| --- | --- |
| `MediaFacts` | `source` (`.metadata` = provisional, `.file` = confirmed), container, the streams as MediaCore `MediaStream`s (so the probe can fill the same type), and profile 7's enhancement-layer type (FEL/MEL, file only). `MediaFacts(version:part:)` builds the provisional facts. |
| `PlaybackEnvironment` | `DeviceCapabilities` (platform, engines in this build, AV1 and Dolby Vision decoding), `DisplayCapabilities` (signals the display shows, Match Content range/frame rate), `AudioRoute` (max PCM channels, AC3/EAC3 passthrough). `.conservative(platform:)` for tests: SDR, stereo. |
| `PlaybackPreferences` | audio/subtitle language, passthrough on/off, profile 7 handling (convert to 8.1 by default, or base layer). |
| `TrackSelection` | the user's explicit audio stream and subtitle (`.automatic`, `.off`, `.stream(id)`). |

`PlaybackPlan`: `engine`, `fallbacks`, `video` (`VideoPlan`: stream, `DolbyVisionHandling`, `output`
signal, `toneMapping` (system/MPV)), `audio` (`AudioPlan`: stream, passthrough or
decode to N channels), `subtitles` (`SubtitlePlan`: selected stream, renderer, the IDs this engine offers),
`display` (`DisplayCriteria`, tvOS only), `notes` (`PlanNote`, each with a user-facing `message`).

**Engine choice:** every engine that plays the file gets a full plan, and the best wins
(picture, then keeping Atmos, then channels), ties going to native → AVPlayer → MPV. Strict preference
order would break rule 3 in one case the property tests found: Dolby Vision with an SDR base layer
(profiles 8.2, 9) on an HDR display without Dolby Vision, where the native engine shows the SDR base
but MPV applies the metadata and shows HDR. MPV never outputs Dolby Vision or HDR10+ metadata.

`PlaybackSession` plans every start, adopts the plan's tracks, and on a failed open re-plans without
the failed engine (not for network errors). Switching to audio the current engine can't play
re-plans with that track and reopens. `session.plan` is public for the stats overlay.

### Rules the planner guarantees (each one is a test)

1. **Total:** every input gives a plan. Unknown or missing facts choose the safest path (never a crash
   or a dead end while any engine could play the file).
2. **Subtitles never change the engine, video or audio plan.** Tested as a
   property: for every golden case, every subtitle choice gives an identical engine/video/audio plan.
3. **Monotonic:** adding a capability (DV display, passthrough route) never produces a worse plan.
4. **The file beats the metadata:** once the demuxer confirms the facts, the plan is recomputed from
   them. If Plex said P8 and the file says P7 FEL, the confirmed plan wins.
5. **Every compromise has a note.** If the plan does less than the best possible output for the file,
   there is a `PlanNote` explaining why. Tested: compare against an "ideal device" plan.
6. **Deterministic:** same inputs, same plan. Golden files are byte-stable.

## 2. The playback flow

1. **Provisional plan** from MediaCore facts (before any bytes): picks the engine, shows badges
   ("Dolby Vision · Atmos") and sets tvOS display criteria early so the TV's mode switch overlaps loading.
2. **Open:** the chosen engine opens the file and reports `MediaFacts` from the file's own headers
   (`dvcC`/`dvvC`, the first RPU for FEL/MEL, real codec parameters).
3. **Confirm:** the planner runs again. Same plan: carry on. Different plan: the engine applies the
   difference (e.g. a different DV conversion), or the app reopens in the next engine, at the same position.
4. **Live re-plan** on events: audio track change, output route change (receiver ↔ AirPods), Mac
   window moves to an SDR screen. Same pure function, new inputs.
5. **Open failure:** next engine in `fallbacks`, logged with the reason. The user only sees an error
   when every engine failed.

## 3. Dolby Vision decisions

`DolbyVisionHandling`: `.native(profile:)` · `.convertToP81(droppingEL: true, wasFEL:)` ·
`.baseLayer` (ignore RPU, play the HDR10/HLG/SDR base) · `.reshapeAndToneMap` (MPV / libplacebo) ·
`.notDolbyVision`.

| File | DV display (Apple TV + DV TV) | HDR10-only display | SDR display / Mac EDR |
| --- | --- | --- | --- |
| **P5** (BL compat 0, IPTPQc2) | native → `.native(5)`, TV in DV mode | native; the system's DV decoder renders for HDR10; else MPV `.reshapeAndToneMap` | native to EDR on Mac; MPV reshape + tone map otherwise. **Never `.baseLayer`:** P5's base is not displayable (green/purple picture) |
| **P7** MEL/FEL (UHD BD, BL compat 6) | native → `.convertToP81` (libdovi port), EL NALs stripped; note says FEL lost if FEL | `.baseLayer` → HDR10 | `.baseLayer` + tone map |
| **P8.1** (BL compat 1) | `.native(8)` | `.baseLayer` → HDR10 | EDR / tone map |
| **P8.4** (HLG) | `.native(8)` | `.baseLayer` → HLG | tone map |
| **P8.2** (SDR base) | `.native(8)` | `.baseLayer` → SDR | `.baseLayer` |
| **P10** (AV1 DV), P4, P9, unknown | `.baseLayer` until verified on hardware | `.baseLayer` | `.baseLayer` (P10.0 like P5: reshape via MPV) |

If the native engine is unavailable (VideoToolbox can't decode the codec), every DV
row falls back to MPV with libplacebo: DV metadata applied, tone-mapped to the best output signal MPV
can send (HDR10 PQ on tvOS/EDR on Mac, *to verify*). That output is correct, but it isn't Dolby Vision.

Sample-entry tags (`hev1` vs `hvc1`) only matter for AVPlayer. The native engine builds its own format
description, so `hev1` MP4s play natively.

## 4. Audio decisions

| Track | Route accepts EAC3 (receiver/TV via HDMI) | Multichannel LPCM only | Stereo (speakers, AirPods) |
| --- | --- | --- | --- |
| EAC3 / EAC3+Atmos | passthrough (Atmos intact) | decode → N ch | decode → 2 ch (spatial audio is the system's job) |
| AC3 | passthrough | decode | decode |
| TrueHD (+Atmos), DTS, DTS-HD MA, DTS:X | decode → LPCM up to route max (note: height objects lost) | decode | decode |
| FLAC, Opus, AAC, PCM… | decode | decode | decode |

Default audio track = preference language, then the best track on *this route*. With 5.1 and no
Atmos, a TrueHD 7.1 and an EAC3 5.1 Atmos track are both fine, so the planner prefers the
lossless one. This scoring is a test table too.

`.passthrough` means "handed to the system compressed": bitstreamed where the
output takes it, decoded by the system otherwise. So AC3/EAC3 go compressed whenever the engine can
(AVPlayer; native with `NativeFeature.passthrough`) and passthrough is allowed, whatever the output;
Atmos counts as kept when the output bitstreams EAC3 or renders spatial audio
(`AudioRoute.rendersSpatialAudio`). `PlaybackPlan.compressedAudio` lists the formats handed over
compressed for any track.

## 5. Subtitle decisions

Computed **after** engine/video/audio are fixed (rule 2). Native engine: text formats go to the
app's overlay; ASS/SSA to libass → bitmap overlay; PGS/VobSub to FFmpeg's decoder → bitmap overlay.
MPV: `.engine`. AVPlayer: text only, drawn by the app. Forced-only, default and language rules
live here, not in the UI.

## 6. Engines apply plans (PlaybackKit)

- `PlayerAdapter.load(_ source:, plan:, startAt:)`. Each engine translates the plan; none of them
  decide anything.
- **MPV applier:** plan → options (`vo=gpu-next`, `target-colorspace-hint`, tone-mapping settings,
  `hdr-compute-peak`, track IDs, `sub-*`). One function, golden-tested (plan in → option list out),
  so mpv's configuration is reviewed as data.
- **Native applier:** plan → pipeline setup (RPU conversion mode, EL stripping, audio renderer format,
  subtitle decoders).
- **Picture steps** (`VideoPlan.processing`): `PlaybackPreferences.frameProcessing`
  asks for steps (upscale, sharpen, interpolate); the planner keeps them only on the native engine,
  only with a stage in this build (`NativeFeature.upscaling`/`.sharpening`/`.frameInterpolation`),
  and never for a picture sent as Dolby Vision (`.native`, `.convertToProfile8`). Each step left out
  gets `PlanNote.frameProcessingSkipped`. Processing never changes the engine choice. Empty
  `processing` is left out of the JSON, so the golden plans are unchanged.
- **`CapabilityProbe`** (platform code, the only place that asks the OS): VideoToolbox decoder
  support, `AVPlayer.availableHDRModes`/`eligibleForHDRPlayback`, `AVDisplayManager`, `NSScreen` EDR
  headroom, `AVAudioSession` route channels and formats. It publishes changes as new
  `DeviceCapabilities`/`OutputCapabilities` values.

## 7. Testing

The golden matrix is 16 file types × 8 device setups in
`Packages/PlaybackPlanner/Tests/PlaybackPlannerTests/Golden/` (`plans.json` exact, `decision-table.md`
readable; `RECORD_PLANS=1` re-records). The property tests run 3,000 generated cases per rule.

- **Golden matrix:** ~15 file profiles (real P5/P7/P8 files' facts, HDR10, HDR10+,
  SDR H.264, 10-bit H.264, VC-1, AV1, DTS-HD, TrueHD Atmos, EAC3 Atmos, PGS/ASS/SRT) × ~8 device
  profiles (Apple TV + DV TV + 5.1 receiver, Apple TV + HDR10 TV, Apple TV + SDR TV, Mac EDR,
  Mac SDR screen, iPhone, AirPods route, stereo TV) → one JSON plan per cell. Any change shows up
  as a readable diff; decisions can be reviewed without reading code.
- **Property tests** for rules 1–3 and 6 over generated inputs.
- **Engine tests:** each applier golden-tested; the contract suite keeps running every engine.
- **Real files:** integration tests probe real DV files (read-only, first seconds) and check
  provisional plan == confirmed plan, or that the difference is expected and noted.
