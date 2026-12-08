# Orpheum

A native Plex client for Apple TV, Mac and iPhone, for movies, TV and music.

## Why

People are using AI to build Photoshop clones overnight. Meanwhile, if you're a video enthusiast with a
library you've carefully built, you still have two choices for quality playback: Plex or Infuse.
Orpheum is a third option. It's for anyone with Apple devices and a Plex server who wants a premium,
high-quality experience without compromise. Plex is first; more servers are coming.

## What makes it good
- **Highest quality.** Original files by default, Dolby Vision (including profile 7), HDR10, HLG and lossless audio.
- **Auto quality.** Adjusts on the fly to avoid buffering (needs a server that can transcode).
- **Its own engine.** VideoToolbox decoding and PGS, VobSub and ASS subtitles, with AVPlayer and libmpv as fallbacks.
- **Music.** A separate Listen mode with gapless, lossless playback, a queue, Plex playlists and a full-screen Now Playing.
- **Native everywhere.** tvOS focus, Liquid Glass, Siri Remote scrubbing and Top Shelf on Apple TV; trackpad swipe-back on Mac.
- **Downloads.** Take movies, shows and music with you on iPhone and Mac: the original file, or a smaller copy converted by your server, played offline.
- **Fast and simple.** A local library cache, offline search, one sign-in and every server merged into one library.
- **The details.** Skip intro and credits, remembered audio and subtitles, scrubbing thumbnails, Plex Home users and synced watch progress.

## Roadmap

| Milestone | Feature | Status |
| --- | --- | --- |
| M0–M3 | Foundations: Plex integration, local library cache and search, playback engines | ✅ Done |
| M4–M5 | Mac app: player, skip intro/credits, remembered tracks, thumbnails, Plex Home, auto quality | ✅ Done |
| M5.5 | Shared redesign across Apple TV, Mac and iPhone | ✅ Done |
| M6 | Apple TV app: Top Shelf, frame rate and HDR matching, playback hardening | ✅ Done |
| M7 | Netflix-style home: genre and decade rows, collections, "Because you watched" | ✅ Done |
| M8 | Search improvements | ✅ Done |
| M9 | Music: Watch and Listen modes, gapless playback, artists, albums, playlists, Now Playing | ✅ Done |
| M9.5 | Release prep: new name and icon, privacy policy, error codes and diagnostic reports, App Store screenshots | ✅ Done |
| M9.6 | Downloads on iPhone and Mac: original files or server conversions at a lower quality, music Space Saver, offline playback | ✅ Done |
| M9.7 | Publishing to the App Store: App Review and release | 🚧 In progress |
| M10 | iCloud settings sync, iPad layouts | ⏳ Not yet completed |
| Later | More servers (e.g. Jellyfin) | ⏳ Not yet completed |

## Contributing

Issues and pull requests are welcome. For anything large, please open an issue first so we can talk it
through.

Requires Xcode 27 with the tvOS platform, plus `brew install xcodegen ffmpeg`.

```sh
xcodegen generate              # creates Orpheum.xcodeproj from project.yml
./scripts/make-fixtures.sh     # test media into Fixtures/media (git-ignored)
./scripts/test.sh              # builds every package for macOS/tvOS/iOS and runs all tests
```

Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` to set your signing team. To run the Plex
integration tests, run the Debug Mac app once and sign in, and the tests reuse that sign-in. Tests
never stream video from the server unless you set `PLEX_TEST_PLAYBACK=1`; the Dolby Vision playback
tests use half-second clips cut once with `RECORD_CLIPS=1 swift test --filter ServerClipRecorder` in
`Packages/AppCore` (into `Fixtures/clips`, git-ignored), and skip without them. The
architecture and the reasons behind it are in [`docs/`](docs/). Start with
[`decisions.md`](docs/decisions.md) and [`playback-architecture.md`](docs/playback-architecture.md).

The code is split into Swift packages. `MediaCore` holds the models, `PlexKit` is the only module that
knows Plex, and `PlaybackKit` holds the engines. Adding another backend, such as Jellyfin, means adding
a new package next to `PlexKit`.

## About me

I'm a full-time software engineer. I built Orpheum with Claude as a pair programmer: I set the
direction, made the product and design calls, reviewed every change, and tested the results on my own
Apple TV, Mac and iPhone. It's the app I wanted for my own library.

## License

Orpheum's own code is licensed under the [Apache License 2.0](LICENSE). Third-party libraries keep
their own licences (several are LGPL); see [`docs/licenses.md`](docs/licenses.md).

The Orpheum name and icon are not covered by that licence: builds you distribute yourself must use a
different name and icon.
