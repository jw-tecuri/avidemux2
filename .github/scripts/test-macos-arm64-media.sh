#!/usr/bin/env bash
# Synthetic media only. Run the CLI from the distribution ZIP, with a scratch profile.
set -euo pipefail
archive=$1
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
ditto -x -k "$archive" "$tmp/bundle"
cd "$tmp"
apps=(bundle/*.app)
test "${#apps[@]}" = 1
cli="$PWD/${apps[0]}/Contents/MacOS/avidemux_cli"
test -x "$cli"

ffmpeg -v error -f lavfi -i testsrc2=s=320x180:r=30:d=4 \
  -f lavfi -i sine=frequency=440:duration=4 \
  -c:v libx264 -g 30 -keyint_min 30 -sc_threshold 0 -c:a aac source.mp4
ffmpeg -v error -f lavfi -i testsrc2=s=320x184:r=24:d=2 \
  -c:v libsvtav1 -preset 11 -crf 35 -an -movflags +write_colr av1.mp4
ffmpeg -v error -f lavfi -i testsrc2=s=320x180:r=24:d=2 \
  -vf format=yuv420p10le -c:v libx265 -preset ultrafast \
  -x265-params 'log-level=error:hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400' \
  -tag:v hvc1 -an hdr.mp4

run() {
  local name=$1 input=$2 body=$3
  mkdir "$name-home"
  cat > "$name.py" <<PY
adm = Avidemux()
if not adm.loadVideo("$PWD/$input"):
    raise("load failed")
$body
adm.setContainer("MP4")
if not adm.save("$PWD/$name.mp4"):
    raise("save failed")
PY
  HOME="$PWD/$name-home" CFFIXED_USER_HOME="$PWD/$name-home" \
    "$cli" --run "$PWD/$name.py" --quit
  test -s "$name.mp4"
  ffmpeg -v error -xerror -i "$name.mp4" -f null -
}
framehashes() {
  ffmpeg -v error -xerror -i "$1" -map 0:v:0 -vf "$2" -f framemd5 - |
    awk -F, '!/^#/ {gsub(/ /,"",$NF);print $NF}'
}
codec() { ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$1"; }
frames() { ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 "$1"; }

run cut source.mp4 'adm.markerA = 1000000
adm.markerB = 3000000
adm.videoCodec("Copy")
adm.audioCodec(0, "Copy")'
framehashes source.mp4 'trim=start_frame=30:end_frame=90' > expected
framehashes cut.mp4 null > actual
test "$(frames cut.mp4)" = 60
test "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 cut.mp4)" = aac
cmp expected actual
echo 'PASS: H.264/AAC copy trim, 60 identical decoded video frames'

test "$(codec av1.mp4)" = av1
# Exercise the non-final av1C child layout from the upstream MP4 nesting fix.
ffprobe -v trace av1.mp4 > av1-trace.log 2>&1
awk '/type:\x27av1C\x27/ {box=1} box && /type:\x27(colr|pasp|btrt)\x27/ {found=1} END {exit !found}' av1-trace.log
run av1-export av1.mp4 'adm.videoCodec("x264")'
test "$(codec av1-export.mp4)" = h264
test "$(frames av1-export.mp4)" = 48
echo 'PASS: AV1 MP4 with a box after av1C, decoded and exported all 48 frames'

test "$(ffprobe -v error -select_streams v:0 -show_entries stream=color_transfer -of csv=p=0 hdr.mp4)" = smpte2084
run hdr-on hdr.mp4 'adm.setHDRConfig(1, 0, 1, 100.0, 0.3, 1)
adm.videoCodec("x264")'
run hdr-off hdr.mp4 'adm.setHDRConfig(0, 0, 1, 100.0, 0.3, 1)
adm.videoCodec("x264")'
test "$(frames hdr-on.mp4)" = 48
test "$(frames hdr-off.mp4)" = 48
test "$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of csv=p=0 hdr-on.mp4)" = yuv420p
framehashes hdr-on.mp4 null > mapped
framehashes hdr-off.mp4 null > unmapped
if cmp -s mapped unmapped; then
  echo 'Tone mapping did not change decoded frames' >&2
  exit 1
fi
echo 'PASS: HDR tone mapping changes output versus disabled control; 48 playable 8-bit frames'
