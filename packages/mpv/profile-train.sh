#!/usr/bin/env bash
# Training workload for mpv, run by scripts/profile.sh while the installed
# build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT is the
# DESTDIR tree (PGO) or the package root (BOLT).
#
# The workload is playback of streamed clips, one per codec family the player
# has to handle, in a headless Wayland session with software rendering. That is
# what exercises the statically linked stack end to end: FFmpeg's HTTP and TLS
# protocols, its demuxers and decoders (H.264, HEVC, VP9, AV1 via dav1d), the
# audio decoder, libplacebo through vo=gpu-next, libass through a subtitle file,
# and mpv's own event loop, cache and VO code.
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

root=${PROFILE_ROOT:?PROFILE_ROOT is required}
mpv=$root/usr/bin/mpv
if [[ ! -x $mpv ]]; then
  profile_warn "no player at $mpv"
  exit 1
fi

work=$PROFILE_DATA/train
mkdir -p "$work"

# 360p, 10 s, ~1 MiB each: small enough to stream four times without dominating
# the build, long enough to move real data through the demuxer, the decoders and
# the renderer. Every clip carries an audio track, so the audio decoder runs too
# even with --ao=null.
clips=(
  "h264|https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4"
  "h265|https://test-videos.co.uk/vids/bigbuckbunny/mp4/h265/360/Big_Buck_Bunny_360_10s_1MB.mp4"
  "vp9|https://test-videos.co.uk/vids/bigbuckbunny/webm/vp9/360/Big_Buck_Bunny_360_10s_1MB.webm"
  "av1|https://test-videos.co.uk/vids/bigbuckbunny/webm/av1/360/Big_Buck_Bunny_360_10s_1MB.webm"
)

# No user configuration, no sound device, no hardware decoding: the container
# has neither an audio server nor a GPU, and the software paths are the ones the
# package ships. --speed=4 plays faster than real time (more decoded frames per
# second of profile), and --loop-file=2 plays each clip three times.
common=(
  --no-config --terminal --really-quiet
  --ao=null --hwdec=no --cache=yes
  --gpu-context=wayland --gpu-api=opengl
  --speed=4 --loop-file=2
)

profile_run_cmd "$mpv" --version

for entry in "${clips[@]}"; do
  name=${entry%%|*}
  url=${entry#*|}
  profile_log "streaming $name"
  profile_gui_session "$mpv" "${common[@]}" --vo=gpu-next "$url" ||
    profile_warn "$name: the playback session did not complete"
done

# Subtitle rendering. Nothing above makes libass shape or rasterise a glyph, so
# a local .ass file forces that path (fontconfig -> harfbuzz -> libass ->
# libplacebo) on every frame of the last pass.
ass=$work/train.ass
cat >"$ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 1280
PlayResY: 720
WrapStyle: 0
ScaledBorderAndShadow: yes

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,DejaVu Sans,48,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,20,20,30,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,{\fad(200,200)}profile training clip
Dialogue: 0,0:00:10.00,0:00:20.00,Default,,0,0,0,,{\an8}second line
ASS

# The legacy renderer does its own shader generation (libplacebo is only used by
# gpu-next), a lavfi chain runs FFmpeg's filter graph, and --start exercises the
# demuxer's seek path.
profile_log 'legacy vo=gpu pass with a libavfilter chain and a seek'
profile_gui_session "$mpv" "${common[@]}" --vo=gpu \
  --loop-file=1 --start=1 --length=7 \
  --vf='lavfi=[scale=960:540,format=yuv420p]' \
  --sub-file="$ass" "${clips[0]#*|}" ||
  profile_warn 'the legacy renderer pass did not complete'

# A rewrite that broke a decoder can still open a window and play nothing, so
# read what the player said about the streams it was given rather than trusting
# that the process stayed alive.
if grep -lE 'Failed to open|Could not open|error while decoding|Failed to recognize' \
  "$PROFILE_DIR"/logs/gui-*/app.log >/dev/null 2>&1; then
  profile_warn 'a training clip failed to play; see the gui-* logs'
fi

profile_log 'mpv training workload finished'
