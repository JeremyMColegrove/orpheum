# Native engine

The primary video engine: FFmpeg demuxes; Apple's frameworks decode and present. It carries out a
`PlaybackPlan` (docs/playback-architecture.md); it decides nothing itself. Paths are under
`Packages/PlaybackKit/Sources/PlaybackKit/` unless stated.

| Engine | Plays |
| --- | --- |
| **Native** (first choice) | Anything VideoToolbox decodes (HEVC, 8-bit H.264, AV1 with hardware) in any container FFmpeg demuxes |
| AVPlayer | HLS: the server's conversions (quality step-down) |
| MPV | Fallback: codecs Apple can't decode (VC-1, MPEG-2, 10-bit H.264, AV1 without hardware) |

## Frame path

```
DemuxLoop thread          video feed queue (userInitiated)                               system
av_read_frame ─► VideoFormat ─► videoQueue ─► VideoDecoder ─► FrameChain ─► RendererSink ─► AVSampleBufferDisplayLayer
 (Demuxer)       .sampleBuffer  (PipelineState, (VTDecompression- (FrameStage)  (CMSampleBuffer)  + AVSampleBufferRender-
                 P7 → 8.1 here   6 s / 96 MB)    Session, sync)                                   Synchronizer (audio clock)
```

- **Demux** (`Native/Pipeline/DemuxLoop.swift`): one thread owns FFmpeg. Network files are read
  through `ReadAheadCache`, a ring file (512 MB on tvOS, 1 GB on Mac) filled by `Range` requests.
- **Packet → sample** (`Native/VideoFormat.swift`): the format description carries
  `hvcC`/`avcC`/`av1C` and `dvcC`/`dvvC`. Colour comes from the stream's VUI first, then the
  container: VideoToolbox doesn't read it from the atoms and would tag HDR10 as BT.709. HDR10
  mastering and content-light metadata come from container side data.
- **`hvcC` without parameter sets** (common in MKV) is rebuilt from the first packet's in-band
  VPS/SPS/PPS (`HEVCParameterSets`). Apple's DV decoder refuses the stream otherwise.
- **Decode** (`Native/VideoDecoder.swift`): VTDecompressionSession, decoder-native IOSurfaces, no
  pixel format requested. VideoToolbox attaches `DolbyVisionRPUData`, `DolbyCompatibilityID` and
  `HDR10PlusData` to the frames. Frames before a seek target use `DoNotOutputFrame`.
- **Why we decode instead of handing the layer compressed samples:** on an idle Mac the layer's
  own decoding drops about one frame every 200 ms. Any other app redrawing (even a foreground
  terminal) hides it, so measure smoothness in an idle background run with the `d` trace.
- **Order** (`FrameReorder`): presentation order from decode timestamps. If those prove wrong
  (guessed MKV DTS), it falls back to a fixed depth (8, up to 16).
- **Pacing** (`FrameLead`): at most 0.5 s *and* 12 frames ahead of the clock (decoded 4K is about
  25 MB a frame). The renderer drops late frames; the engine never does.
- **Failure handling:** `DecodeFailurePolicy` rebuilds the session once, then throws, so
  `EngineAttempts` falls back. A renderer `.failed` re-seeks in place (3 recoveries per 30 s
  allowed). A lost session re-seeks at the next keyframe.

## Structure

```
NativeEngine (PlayerAdapter: translates calls, sends events)
 ├─ PlaybackCore        the brain: transport state, seeks, buffering rules, catch-up rate
 │   ├─ PlaybackClock   the only code that touches AVSampleBufferRenderSynchronizer (lint)
 │   └─ BufferPolicy    pure: stall / resume / end, and "may the clock start after this seek"
 ├─ NativeTracks        stream index ↔ TrackID
 ├─ SubtitleController  the subtitle to draw now; ASSRenderScheduler (one libass render at a time)
 ├─ PlaybackTracer      the Debug trace; only watches
 └─ NativePipeline      coordinator below the main actor
     ├─ SampleQueues    the one lock, around PipelineState (a plain, tested value)
     ├─ DemuxLoop       open, seek, audio resync, read, route packets
     ├─ SubtitleSinks   text / bitmap / libass decoders
     ├─ AudioFeed       queue → audio renderer
     └─ VideoFeed       queue → VideoDecoder → FrameChain → RendererSink → video renderer
```

- **One seek path.** Opening, `seek(to:)`, redisplay and play-after-end are all a `SeekRequest`
  through `PlaybackCore.seek`. A newer seek supersedes one still waiting for its preroll.
- **Frame stages** (`Native/Frames/`): `FrameStage` is the slot for any step after decoding
  (upscaling, sharpening, interpolation). Stages take pictures in and give any number out, and
  have `flush`, `drain` and `configure`. `FrameChain` times each stage and leaves out one that
  fails ("Processing Off" in stats). `VideoFrame.replacingPixels` keeps HDR/DV attachments. Only
  `PassthroughStage` exists. Dolby Vision pictures stay out of processing until it's verified on
  hardware that a stage's output keeps HDR metadata.
- **The display layer must be in a window before frames are enqueued**, or they're never shown;
  `redisplay()` re-enqueues when the view moves to a window.

## Dolby Vision

- **Profiles 5 and 8** go through the system's DV decoder as they are.
- **Profile 7 → 8.1** (`Native/DolbyVision/`): a Swift port of libdovi's mode 2, byte-identical
  to libdovi (`LibdoviReferenceTests`, fixture `Fixtures/dolbyvision/art-p7-rpus.bin`). It removes
  the enhancement layer (`UNSPEC63`) and the NLQ residual, makes FEL reshaping curves identity
  (MEL keeps them) and sets 8.1 matrices. Why not libdovi itself: its `unimplemented!()` paths
  panic across the C API and abort the app. RPUs that can't be converted are dropped and counted.
  Only single-track P7 is converted; anything else plays its HDR10 base layer.
- **tvOS display criteria** come from the real format description, so DV switches the TV into DV.
  The chain's *output* frame rate is used.

## Audio

- **AC3/EAC3 go to the renderer compressed**: the system bitstreams them over HDMI (Atmos intact)
  or decodes them itself, which keeps Atmos on spatial headphones.
- **Everything else** (TrueHD, DTS, FLAC, Opus, AAC…) is decoded by FFmpeg to float PCM. Every
  channel is kept, in file order, at the file's rate, each with its own `AudioChannelDescription`.
  The format conversion uses unspecified layouts, so it never remixes. Buffer times follow a
  running sample clock, reset only when a container timestamp is more than 40 ms off.
- **Track switches and delay changes restart only the audio** (0.4 s ahead while playing). The
  picture never stops.
- **When the system flushes the renderer** (an HDMI audio format change), the audio restarts. It
  re-seeks only if no audio arrives within 1 s.

## Subtitles

- **Text** (SRT, WebVTT, mov_text) is drawn by the app in the user's style.
- **PGS/VobSub/DVB** are decoded by FFmpeg into BGRA images placed as fractions of the subtitle
  canvas. PGS has no end times: each display set ends the previous one, and a cue nothing ends
  stops after 30 s.
- **ASS/SSA** is rendered by libass with the file's attached fonts (CoreText fallback), at the
  picture's on-screen pixel size, 20 renders a second at most. It keeps its author's style.

## Platform limits (true for every app)

- TrueHD/DTS-HD can't be bitstreamed on Apple TV; they're decoded to multichannel PCM, and
  TrueHD Atmos / DTS:X objects are lost (FFmpeg gives the bed).
- The system DV decoder is single-layer, so P7 FEL detail is lost in conversion (see "Open" below).
- On a Mac, DV and HDR are shown through EDR. True DV output needs an Apple TV and a DV display.
- No Apple TV decodes AV1 in hardware, so AV1 on tvOS goes to MPV.

## Open

- **HDR AV1 without container colour tags** decodes as BT.709 (no OBU sequence-header parse).
  Verify with a real file first.
- **MPV fallback HDR:** no `target-colorspace-hint`/tone-mapping options and no EDR on its layer,
  while tvOS may have switched the TV to HDR10.
- **Detail processing** (off by default, SDR only): MetalFX spatial upscaling (Lanczos fallback)
  when the output is larger than the source, light luma sharpening, and 8-bit debanding. Budget:
  under 4 ms per stage at 4K24 on an A15. It needs a known pixel format (`x420`/`420v`), checked
  to keep zero-copy and the DV attachments.
- **P7 FEL composite:** decode the BL and EL with VideoToolbox, then a Metal stage reshapes the BL
  with the RPU curves (already parsed: `DolbyVisionRPU.Mapping.curves`), adds the dequantised,
  2×-upsampled EL residual (`DolbyVisionRPU.NLQ`), and attaches the identity-curve 8.1 RPU.
  Hardware spike questions: does the TV stay in DV mode for a picture we wrote, and which pixel
  formats are accepted? References: libdovi (MIT), libplacebo's reshaping shader (LGPL; check
  the licence before reading it closely), DoViBaker, ETSI GS CCM 001 / TS 103 572.
- **Tone mapping** (on hold): leave DV TVs alone; on Mac EDR, a BT.2390 EETF from per-scene
  metadata against the live headroom is the biggest win; HDR10-only TVs and SDR after that.
