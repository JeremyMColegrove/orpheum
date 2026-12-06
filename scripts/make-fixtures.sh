#!/usr/bin/env bash
# Generates 2-second test clips into Fixtures/media/ (git-ignored).
# Requires: ffmpeg (with libx264, libx265, libsvtav1), python3.
# Re-run with FORCE=1 to regenerate files that already exist.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Fixtures/media"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

command -v ffmpeg >/dev/null || { echo "error: ffmpeg not found (brew install ffmpeg)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "error: python3 not found" >&2; exit 1; }

FF=(ffmpeg -hide_banner -loglevel error -y)
DUR=2
SIZE=1280x720
VIDEO=(-f lavfi -t "$DUR" -i "testsrc2=size=$SIZE:rate=24")
AUDIO=(-f lavfi -t "$DUR" -i "sine=frequency=440:sample_rate=48000")
H264=(-c:v libx264 -preset veryfast -pix_fmt yuv420p)
SKIPPED=()

has_encoder() { ffmpeg -hide_banner -encoders 2>/dev/null | awk '{print $2}' | grep -qx "$1"; }

# make NAME CMD... : runs CMD unless NAME exists (and FORCE is not set). CMD writes to $WORK/NAME.
make() {
  local name="$1"; shift
  if [[ -f "$OUT/$name" && -z "${FORCE:-}" ]]; then echo "  exists  $name"; return; fi
  "$@"
  mv "$WORK/$name" "$OUT/$name"
  echo "  made    $name"
}

require() {  # require ENCODER NAME : returns 1 (and records a skip) if the encoder is missing
  if has_encoder "$1"; then return 0; fi
  echo "  SKIP    $2 (this ffmpeg build has no '$1' encoder)"
  SKIPPED+=("$2")
  return 1
}

# ---- Subtitle sources -------------------------------------------------------------------------
cat > "$WORK/sub.srt" <<'SRT'
1
00:00:00,200 --> 00:00:01,800
Sidecar SRT subtitle
SRT

cat > "$WORK/sub_fr.srt" <<'SRT'
1
00:00:00,200 --> 00:00:01,800
Sous-titre SRT
SRT

cat > "$WORK/sub.vtt" <<'VTT'
WEBVTT

00:00:00.200 --> 00:00:01.800
Sidecar WebVTT subtitle
VTT

cat > "$WORK/sub.ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 1280
PlayResY: 720

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Helvetica,48,&H0000FFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,3,1,2,40,40,40,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.20,0:00:01.80,Default,,0,0,0,,{\an8}Styled {\i1}ASS{\i0} subtitle
ASS

cat > "$WORK/chapters.txt" <<'META'
;FFMETADATA1
[CHAPTER]
TIMEBASE=1/1000
START=0
END=700
title=Opening
[CHAPTER]
TIMEBASE=1/1000
START=700
END=1400
title=Middle
[CHAPTER]
TIMEBASE=1/1000
START=1400
END=2000
title=Ending
META

echo "Writing fixtures to $OUT"

# ---- Video codecs -----------------------------------------------------------------------------
make h264_aac.mp4 "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" "${H264[@]}" -c:a aac -b:a 128k \
  -movflags +faststart "$WORK/h264_aac.mp4"

if require libx265 hevc_hvc1.mp4; then
  make hevc_hvc1.mp4 "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -c:v libx265 -preset fast -pix_fmt yuv420p \
    -x265-params log-level=error -tag:v hvc1 -c:a aac -movflags +faststart "$WORK/hevc_hvc1.mp4"
fi

if require libx265 hevc_hdr10.mkv; then
  HDR10="log-level=error:hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc"
  HDR10+=":master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"
  make hevc_hdr10.mkv "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -c:v libx265 -preset fast -pix_fmt yuv420p10le \
    -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -x265-params "$HDR10" \
    -c:a aac "$WORK/hevc_hdr10.mkv"
fi

if require libsvtav1 av1.mkv; then
  make av1.mkv env SVT_LOG=1 "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -c:v libsvtav1 -preset 10 -pix_fmt yuv420p \
    -c:a aac "$WORK/av1.mkv"
fi

# ---- Audio codecs in MKV ----------------------------------------------------------------------
audio_mkv() {  # audio_mkv ENCODER NAME [extra args]
  local enc="$1" name="$2"; shift 2
  if require "$enc" "$name"; then
    make "$name" "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" "${H264[@]}" -c:a "$enc" "$@" "$WORK/$name"
  fi
}
audio_mkv ac3    audio_ac3.mkv
audio_mkv eac3   audio_eac3.mkv
audio_mkv dca    audio_dts.mkv    -strict -2
audio_mkv truehd audio_truehd.mkv -strict -2
audio_mkv flac   audio_flac.mkv

# 7.1 hi-res, audio only: channel n carries a (n+1)×250 Hz tone, so tests can check channel order,
# labels, the 96 kHz rate and 24-bit exactness through the decoder (AudioChannelLayoutTests).
TONES=$(for n in 1 2 3 4 5 6 7 8; do printf '0.5*sin(%d*2*PI*t)|' $((n * 250)); done)
make audio_flac_7_1_96k.mkv "${FF[@]}" -f lavfi -i "aevalsrc=${TONES%|}:s=96000:d=0.5:c=7.1" \
  -c:a flac -sample_fmt s32 -bits_per_raw_sample 24 "$WORK/audio_flac_7_1_96k.mkv"

# ---- Embedded subtitles -----------------------------------------------------------------------
make subs_ass.mkv "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -i "$WORK/sub.ass" \
  -map 0:v -map 1:a -map 2:s "${H264[@]}" -c:a aac -c:s ass \
  -metadata:s:s:0 language=eng -metadata:s:s:0 title="English (ASS)" "$WORK/subs_ass.mkv"

# FFmpeg cannot encode PGS; scripts/gen_pgs.py writes a .sup stream that we mux in as-is.
python3 "$ROOT/scripts/gen_pgs.py" "$WORK/sub.sup" --width 1280 --height 720
make subs_pgs.mkv "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -i "$WORK/sub.sup" \
  -map 0:v -map 1:a -map 2:s "${H264[@]}" -c:a aac -c:s copy \
  -metadata:s:s:0 language=eng "$WORK/subs_pgs.mkv"

# Two audio and two subtitle tracks, for track-switching tests.
make multi_track.mkv "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" \
  -f lavfi -t "$DUR" -i "sine=frequency=880:sample_rate=48000" -i "$WORK/sub.ass" -i "$WORK/sub_fr.srt" \
  -map 0:v -map 1:a -map 2:a -map 3:s -map 4:s "${H264[@]}" -c:a:0 aac -c:a:1 ac3 -c:s:0 ass -c:s:1 subrip \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=fre "$WORK/multi_track.mkv"

# The same for AVPlayer: two audio tracks (AAC, AC3) and two embedded text subtitles (mov_text).
make multi_track.mp4 "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" \
  -f lavfi -t "$DUR" -i "sine=frequency=880:sample_rate=48000" -i "$WORK/sub.srt" -i "$WORK/sub_fr.srt" \
  -map 0:v -map 1:a -map 2:a -map 3:s -map 4:s "${H264[@]}" -c:a:0 aac -c:a:1 ac3 -c:s mov_text \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=fre -movflags +faststart "$WORK/multi_track.mp4"

# ---- MP4 with sidecar subtitles ---------------------------------------------------------------
make sidecar.mp4 "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" "${H264[@]}" -c:a aac -movflags +faststart "$WORK/sidecar.mp4"
for ext in srt ass vtt; do
  name="sidecar.en.$ext"
  if [[ -f "$OUT/$name" && -z "${FORCE:-}" ]]; then echo "  exists  $name"; else cp "$WORK/sub.$ext" "$OUT/$name"; echo "  made    $name"; fi
done

# ---- Chapters ---------------------------------------------------------------------------------
for ext in mp4 mkv; do
  make "chapters.$ext" "${FF[@]}" "${VIDEO[@]}" "${AUDIO[@]}" -i "$WORK/chapters.txt" \
    -map 0:v -map 1:a -map_metadata 2 -map_chapters 2 "${H264[@]}" -c:a aac "$WORK/chapters.$ext"
done

# ---- Gapless music -----------------------------------------------------------------------
# One continuous 3 s, 441 Hz stereo sine at 44.1 kHz, cut at sample 60,417 (1.37 s: inside a codec
# frame for FLAC, MP3 and AAC alike), each half encoded on its own. Played back to back, the halves
# must join into the original wave: no samples lost or added, no click (MusicEngineTests).
GAPLESS_SRC=(-f lavfi -i "aevalsrc=0.5*sin(441*2*PI*t)|0.5*sin(441*2*PI*t):s=44100:d=3")
gapless_pair() {  # gapless_pair ENCODER EXT [codec args]
  local enc="$1" ext="$2"; shift 2
  require "$enc" "gapless_1.$ext" || return 0
  make "gapless_1.$ext" "${FF[@]}" "${GAPLESS_SRC[@]}" -af "atrim=end_sample=60417" -c:a "$enc" "$@" "$WORK/gapless_1.$ext"
  make "gapless_2.$ext" "${FF[@]}" "${GAPLESS_SRC[@]}" -af "atrim=start_sample=60417,asetpts=N/SR/TB" -c:a "$enc" "$@" "$WORK/gapless_2.$ext"
}
gapless_pair flac flac
gapless_pair libmp3lame mp3 -b:a 192k
gapless_pair aac m4a -b:a 192k

if ((${#SKIPPED[@]})); then
  echo "Done, but skipped (missing encoders): ${SKIPPED[*]}"
else
  echo "Done."
fi
