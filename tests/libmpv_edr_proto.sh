#!/bin/sh
# Usage: tests/libmpv_edr_proto.sh <dir with the macOS *.xcframework> <subcommand> [args ...]
#
# Builds and runs libmpv_edr_proto.m, the prototype for HDR (EDR) output
# through the render API: gpu-next renders into a 10-bit / half-float
# IOSurface, Metal presents it in a CAMetalLayer that asks for EDR. See the
# comment at the top of libmpv_edr_proto.m for the subcommands:
#
#   check                  offscreen output values (exit status 1 on failure)
#   play <file|url> [...]  window on the secondary screen (--screen N to move
#                          it), cadence / GPU time / EDR headroom
#   vsynctest [attime]     windowed present cadence without mpv
#
# play needs a sample that can't be committed: a local file or a media server
# stream URL (only read). The EDR headroom only rises on a screen with
# "High Dynamic Range" turned on in System Settings > Displays.
#
# Not part of libmpv_smoke.sh: the route is only being evaluated.
set -eu

DIR="$1"
shift
SLICE=macos-arm64_x86_64
OUT="$(mktemp -d)"

flags=""
for framework in "$DIR"/*.xcframework; do
  flags="$flags -F$framework/$SLICE -Wl,-rpath,$framework/$SLICE"
done
# shellcheck disable=SC2086
clang -O2 -fobjc-arc -Wall -Wno-deprecated-declarations $flags -framework Mpv -framework OpenGL \
  -framework Metal -framework QuartzCore -framework AppKit -framework AVFoundation \
  -framework IOSurface -framework CoreVideo -framework VideoToolbox -framework CoreMedia \
  -o "$OUT/libmpv_edr_proto" "$(dirname "$0")/libmpv_edr_proto.m"
# play stops itself after --seconds (default 20); the alarm only catches hangs.
perl -e 'alarm 280; exec @ARGV' "$OUT/libmpv_edr_proto" "$@"
