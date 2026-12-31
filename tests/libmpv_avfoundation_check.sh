#!/bin/sh
# Usage: tests/libmpv_avfoundation_check.sh <dir with the macOS *.xcframework>
#
# Runs libmpv_avfoundation_check.m for both architectures on small PQ, HLG and
# SDR clips (10 and 8 bit) made with the ffmpeg on PATH (needs libx265 and
# libx264; skipped without libx265).
# Needs macOS 14 and a GUI session, shows no window.
set -eu

DIR="$1"
SLICE=macos-arm64_x86_64
if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q libx265; then
  echo "skip libmpv_avfoundation_check: no ffmpeg with libx265"
  exit 0
fi
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

clip() {
  ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=s=1280x720:r=30:d=6 \
    -vf "setparams=color_primaries=bt2020:color_trc=$2:colorspace=bt2020nc,format=yuv420p10le" \
    -c:v libx265 -preset ultrafast -x265-params log-level=error:keyint=30 "$OUT/$1"
}
clip pq.mp4 smpte2084
clip pq.mkv smpte2084
clip hlg.mp4 arib-std-b67

sdr() {
  ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=s=1280x720:r=30:d=6 \
    -vf "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,format=$2" \
    -c:v "$3" -preset ultrafast -g 30 "$OUT/$1" 2>"$OUT/log" || { cat "$OUT/log"; exit 1; }
}
sdr sdr10.mkv yuv420p10le libx265
sdr sdr8.mkv yuv420p libx265
sdr sdr8.mp4 yuv420p libx265
sdr h264.mkv yuv420p libx264

flags=""
for framework in "$DIR"/*.xcframework; do
  flags="$flags -F$framework/$SLICE -Wl,-rpath,$framework/$SLICE"
done
status=0
for arch in arm64 x86_64; do
  # shellcheck disable=SC2086
  clang -arch "$arch" -fobjc-arc -mmacosx-version-min=14.0 $flags -framework Mpv \
    -framework AVFoundation -framework QuartzCore -framework CoreGraphics -framework Foundation \
    -o "$OUT/check-$arch" "$(dirname "$0")/libmpv_avfoundation_check.m"
  while read -r file format colour; do
    echo "--- libmpv_avfoundation_check $file ($arch)"
    perl -e 'alarm 60; exec @ARGV' arch "-$arch" "$OUT/check-$arch" "$OUT/$file" \
      "$colour" "$format" </dev/null || status=1
  done <<EOF
pq.mp4 p010 pq bt.2020
pq.mkv p010 pq bt.2020
hlg.mp4 p010 hlg bt.2020
sdr10.mkv p010 bt.1886 bt.709
sdr8.mkv nv12 bt.1886 bt.709
sdr8.mp4 nv12 bt.1886 bt.709
h264.mkv nv12 bt.1886 bt.709
EOF
done
exit "$status"
