# Third-party licences

## What ships

Checked against the tvOS Release build (arm64, 51 MB, unstripped). Every
MPVKit library is a **static** archive linked into the app's executable; `otool -L` shows only Apple
system libraries. Sizes are each library's share of the executable, matched symbol by symbol
(approximate; an App Store archive also strips the ~15 MB symbol table).

**The list the app shows is `Packages/AppUI/Sources/AppUI/Resources/Legal/acknowledgements.json`**
(Settings > About > Acknowledgements, with every licence text in `Legal/Licenses`). Keep it and this
table in step; `AcknowledgementTests` fails when the MPVKit or GRDB version changes without it. The
versions below are the upstream sources MPVKit builds (from each `mpvkit/*-build` repository's build
script).

| Component | Version | Licence | Size | Used by |
| --- | --- | --- | --- | --- |
| FFmpeg libavcodec | n9.0.2 (MPVKit LGPL build) | **LGPL-3.0+**: MPVKit configures FFmpeg with `--enable-version3` | 10.9 MB | native engine, MPV |
| FFmpeg libavutil / libavformat / libswresample | n9.0.2 | LGPL-3.0+ (as above) | 1.7 / 1.2 / 0.1 MB | native engine, MPV |
| FFmpeg libswscale / libavfilter | n9.0.2 | LGPL-3.0+ (as above) | 1.2 / 0.5 MB | MPV only |
| [MPVKit](https://github.com/mpvkit/MPVKit) libmpv (`MPVKit` product) | 1.1.0-n9.0.2 | **LGPL-3.0** as MPVKit distributes it (its README: the bundles with libmpv and FFmpeg "are also licensed under the LGPL v3.0"); upstream mpv 0.41.0 (`-Dgpl=false`) is LGPL-2.1+ | 1.2 MB | MPV |
| MoltenVK (with SPIRV-Cross) | 1.4.2 | Apache-2.0 | 4.9 MB | MPV only (Vulkan output) |
| shaderc (glslang, SPIRV-Tools); SPIRV-Cross vulkan-sdk-1.4.309.0 | 2025.5.0 | Apache-2.0 (glslang: BSD-3 and others) | 3.8 MB | MPV only (libplacebo shader compiler) |
| libplacebo | 7.360.1 | LGPL-2.1+ | 0.7 MB | MPV only |
| gnutls | 3.8.11 | LGPL-2.1+ | 1.7 MB | MPV only (FFmpeg `https://` for URLs mpv opens) |
| nettle, hogweed | 3.10 (gnutls-build 3.8.11) | LGPL-3.0+ or GPL-2.0+ (we use LGPL-3.0) | 0.5 MB | gnutls |
| gmp | 6.2.1 (gnutls-build 3.8.11) | LGPL-3.0+ or GPL-2.0+ (we use LGPL-3.0) | 0.4 MB | gnutls |
| lcms2 | 2.17.0 | MIT | 0.2 MB | MPV only |
| libdovi | 3.3.2 | MIT | 0.3 MB | MPV only (see below) |
| uchardet | 0.0.8 | MPL-1.1 / GPL-2.0+ / LGPL-2.1+ (we use LGPL-2.1) | 0.2 MB | MPV only (subtitle charset) |
| libbluray | 1.4.0 | LGPL-2.1+ | 0.2 MB | MPV only |
| libass | 0.17.5 | ISC | 0.2 MB | native engine (styled ASS), MPV |
| FreeType | 2.14.3 (libass-build 0.17.5) | FTL (chosen over GPL-2.0) | 0.5 MB | libass |
| HarfBuzz | 14.2.0 (libass-build 0.17.5) | MIT ("Old MIT") | 0.9 MB | libass |
| FriBidi | 1.0.16 (libass-build 0.17.5) | LGPL-2.1+ | 0.1 MB | libass |
| libunibreak | 6.1 (libass-build 0.17.5) | zlib | 0.1 MB | libass |
| dav1d | 1.5.3 | BSD-2-Clause | 0.6 MB | FFmpeg (AV1 software decoding) |
| uavs3d | 1.2.1 | BSD-3-Clause | 0.4 MB | FFmpeg (AVS3, a Chinese broadcast codec; nothing of ours needs it) |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | 7.12.0 | MIT | | LibraryStore |
| [dolby_vision / libdovi](https://github.com/quietvoid/dovi_tool) **Swift port** | 3.4.0 (port) | MIT | | `PlaybackKit/Native/DolbyVision`: our port of its RPU parsing, writing and profile 7 → 8.1 conversion. Needs its notice: "Copyright (c) 2026 quietvoid" + the MIT permission notice |

**Not in the binary:** OpenSSL (`Libssl`, `Libcrypto`: downloaded with MPVKit, 0 symbols linked; FFmpeg
uses gnutls), `Libsmbclient` (GPL, `MPVKit-GPL` only) and LuaJIT (macOS only in MPVKit's manifest; 0 symbols in the Mac app).

**Empty stubs:** the app's `Frameworks/` folder holds 27 MPVKit `.framework` bundles (1.6 MB) whose
binaries are placeholder dylibs with no code. Xcode adds them when it embeds static xcframeworks;
nothing loads them. Release builds remove them (`scripts/strip-stub-frameworks.sh`): their `MinimumOSVersion 100.0`
fails App Store validation.

## libdovi and Apple's frameworks

Apple ships no libdovi, and AVFoundation/VideoToolbox have no public API to parse or convert Dolby
Vision RPUs, so there's no system copy to use instead. Apple's frameworks *decode and output* Dolby
Vision by themselves (profiles 5 and 8 through AVPlayer and the native engine's VideoToolbox path),
and we already rely on that. Our only RPU work (profile 7 → 8.1) is the Swift port above, so the app's
own code never calls libdovi.

The libdovi binary in the app comes from MPVKit. Only libplacebo calls it
(`pl_hdr_metadata_from_dovi_rpu`: brightness metadata for tone mapping). mpv's Dolby Vision reshaping
uses FFmpeg's own RPU parser (`ff_dovi_rpu_parse`). `LibdoviReferenceTests` links libdovi as the
byte-for-byte reference for the port (tests only). libdovi is MIT, so it needs a notice but has no
other licensing cost.

## LGPL obligations (FFmpeg, libmpv, libplacebo, FriBidi, libbluray, gnutls, nettle, gmp)

**The app is open source,** buildable by anyone, possibly sold on the App Store.
Publishing the app's complete source and build meets the LGPL's relinking requirement (LGPL-2.1 §6,
LGPL-3 §4): anyone can rebuild the app against a modified library and install it on their own device
(Xcode, including a free Personal Team). **So static linking stays; no dynamic frameworks or object-file
archive are needed.** For every public release:

1. **Our licence: Apache-2.0** (`LICENSE`). The README reserves the Orpheum name and icon for our own builds.
2. **Each release is tagged automatically** by `.github/workflows/release.yml`: a push to `main` that changes `MARKETING_VERSION` or `CURRENT_PROJECT_VERSION` in `project.yml` tags that commit `v<version>+<build>`. Bump both, in every target, in the commit you archive for App Store Connect.
3. **The LGPL sources are mirrored on every release:** the same workflow downloads each component's `sourceArchives` from `acknowledgements.json` (upstream source plus MPVKit's build scripts and patches) and attaches them, with `SHA256SUMS.txt`, to the GitHub release. LGPL-2.1 §6(c) asks for at least three years: keep old releases.
4. **Acknowledgements in the app:** Settings > About lists every component with its version, licence, copyright, purpose and source, and shows the full licence texts (`Resources/Legal/Licenses`); the app's own licence and terms of use are there too.
5. **Custom EULA:** `Packages/AppUI/Sources/AppUI/Resources/Legal/EULA.txt` (Settings > About > Terms of Use). It has Apple's minimum terms, says the open-source components keep their own licences and allows modification, relinking and reverse engineering to debug modifications. **Paste it into App Store Connect** (App Information > License Agreement) for each app. Have an open-source licensing lawyer review it once; the release workflow refuses to release while it has `OWNER TO FILL` placeholders.
6. **LGPL-3 (FFmpeg as MPVKit builds it, MPVKit's bundles, nettle, gmp):** the "Installation Information" rule is met in practice by the published source and Xcode project. Rebuilding FFmpeg and libmpv ourselves to ship them as LGPL-2.1 is optional.
7. **Never use the `MPVKit-GPL` product:** it brings in GPL-only components (Samba), which would put the whole app under the GPL. **Checked:** our linked binary contains no Samba symbols.
8. **History audited:** no tokens, server addresses, account details or personal fixtures in any commit; author emails rewritten to the GitHub no-reply address. Repeat the audit before making the repository public if fixtures were re-recorded.

## Tools (not shipped)

FFmpeg (used by `scripts/make-fixtures.sh`) and XcodeGen run on the developer's machine only.
