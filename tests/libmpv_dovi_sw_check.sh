#!/bin/sh
# Usage: DOVI_SAMPLE=<file or URL> tests/libmpv_dovi_sw_check.sh <dir with the macOS *.xcframework> [seconds ...]
#
# Checks that the software render API decodes Dolby Vision profile 5 like
# gpu-next does (patches/mpv-sw-render-dovi.patch), see libmpv_dovi_sw_check.c.
# Needs a profile 5 sample, which can't be committed: pass a local file or a
# media server stream URL (only read). Without DOVI_SAMPLE the check is skipped.
# DOVI_CHECK_OUT=<dir> also writes the compared frames as BMP files.
set -eu

DIR="$1"
shift
SLICE=macos-arm64_x86_64

if [ -z "${DOVI_SAMPLE:-}" ]; then
  echo "skip libmpv_dovi_sw_check: set DOVI_SAMPLE to a Dolby Vision profile 5 file or URL"
  exit 0
fi

OUT="$(mktemp -d)"
flags=""
for framework in "$DIR"/*.xcframework; do
  flags="$flags -F$framework/$SLICE -Wl,-rpath,$framework/$SLICE"
done
# shellcheck disable=SC2086
clang -O2 -Wno-deprecated-declarations $flags -framework Mpv -framework OpenGL \
  -o "$OUT/libmpv_dovi_sw_check" "$(dirname "$0")/libmpv_dovi_sw_check.c"
perl -e 'alarm 280; exec @ARGV' "$OUT/libmpv_dovi_sw_check" "$DOVI_SAMPLE" "$@"
