#!/bin/sh
# Usage: tests/libmpv_avfoundation_check.sh <dir with the macOS *.xcframework>
#
# Runs libmpv_avfoundation_check.m for both architectures on small PQ and HLG
# clips made with the ffmpeg on PATH (needs libx265; skipped without it).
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
  for run in "pq.mp4 pq" "pq.mkv pq" "hlg.mp4 hlg"; do
    echo "--- libmpv_avfoundation_check ${run% *} ($arch)"
    perl -e 'alarm 60; exec @ARGV' arch "-$arch" "$OUT/check-$arch" "$OUT/${run% *}" \
      "${run#* } bt.2020" || status=1
  done
done
exit "$status"
