#!/bin/sh
# Usage: tests/libmpv_smoke.sh <dir with the macOS *.xcframework>
#
# Run after building mk-out-archive-xcframeworks-macos-universal-video-full and
# extracting the archive. Fails when:
# - any framework still has undefined symbols resolved at runtime
#   ("dynamically looked up"), e.g. cocoa_* when Swift is disabled;
# - any slice loads a library that is neither a system one nor in the archive
#   (check_framework_deps.sh; the programs below only run the host arch);
# - libmpv_smoke.c fails or hangs (mpv_terminate_destroy never returning),
#   for either architecture (x86_64 runs under Rosetta);
# - libmpv_osd_check.c finds OSD / subtitle text missing or stale with
#   gpu-next (Apple OpenGL PBO uploads, see the libplacebo patch).
# - libmpv_dovi_sw_check.c finds the software render API not decoding Dolby
#   Vision like gpu-next (only with DOVI_SAMPLE set, see that script).
set -eu

DIR="$1"
SLICE=macos-arm64_x86_64
OUT="$(mktemp -d)"

# hwdec_mac_gl.c uses these without mpv linking IOSurface.framework; every GUI
# process has it loaded, and media-kit's v0.6.2 build had the same two lookups.
ALLOWED='_IOSurfaceGetHeightOfPlane|_IOSurfaceGetWidthOfPlane'

status=0
for framework in "$DIR"/*.xcframework; do
  name="$(basename "$framework" .xcframework)"
  binary="$framework/$SLICE/$name.framework/Versions/A/$name"
  for arch in arm64 x86_64; do
    lookups="$(nm -arch "$arch" -m "$binary" | grep "dynamically looked up" | grep -E -v "$ALLOWED" || true)"
    if [ -n "$lookups" ]; then
      echo "FAIL $name ($arch) has dynamically looked up symbols:"
      echo "$lookups"
      status=1
    fi
  done
done
[ "$status" = 0 ] && echo "ok no dynamically looked up symbols"
sh "$(dirname "$0")/check_framework_deps.sh" "$DIR" || status=1

flags=""
for framework in "$DIR"/*.xcframework; do
  flags="$flags -F$framework/$SLICE -Wl,-rpath,$framework/$SLICE"
done
# Both slices, the x86_64 one under Rosetta: the static checks above miss
# anything that only fails when dyld or mpv actually runs (v0.7.3-vidzer.1/.2
# crashed on Intel Macs while the arm64 runs here were fine).
for arch in arm64 x86_64; do
  if ! arch "-$arch" /usr/bin/true 2>/dev/null; then
    echo "FAIL cannot run $arch here (install Rosetta: softwareupdate --install-rosetta)"
    status=1
    continue
  fi
  for test in libmpv_smoke libmpv_osd_check; do
    echo "--- $test ($arch)"
    # shellcheck disable=SC2086
    clang -arch "$arch" -Wno-deprecated-declarations $flags -framework Mpv -framework OpenGL \
      -o "$OUT/$test-$arch" "$(dirname "$0")/$test.c"
    perl -e 'alarm 60; exec @ARGV' arch "-$arch" "$OUT/$test-$arch" || status=1
  done
done
sh "$(dirname "$0")/libmpv_dovi_sw_check.sh" "$DIR" || status=1
exit "$status"
