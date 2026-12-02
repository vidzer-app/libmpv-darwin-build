#!/bin/sh
# Usage: tests/check_framework_deps.sh <dir with the *.xcframework>
#
# Every slice and architecture of every framework may only load system
# libraries (/usr/lib, /System/Library) or frameworks shipped in the same
# archive (@rpath/<Name>.framework). Anything else fails to load at launch.
#
# This caught FFmpeg linking @rpath/libswiftCoreMedia.dylib (renamed to
# SwiftCoreMedia.framework when packaging) instead of CoreMedia: with a
# deployment target below iOS 12.2 / macOS 10.14.4, the Xcode 26+ SDKs record
# CoreMedia symbols against that back-deployment library, which no app ships.
# The macOS x86_64 slice of v0.7.3-vidzer.1/.2 had it, and the smoke tests only
# ran arm64, so nothing loaded it before release.
set -eu

DIR="$1"
bundled=""
for framework in "$DIR"/*.xcframework; do
  bundled="$bundled $(basename "$framework" .xcframework)"
done

status=0
for framework in "$DIR"/*.xcframework; do
  name="$(basename "$framework" .xcframework)"
  for slice_dir in "$framework"/*/; do
    slice="$(basename "$slice_dir")"
    binary="$slice_dir$name.framework/$name"
    [ -f "$binary" ] || binary="$slice_dir$name.framework/Versions/A/$name"
    for arch in $(lipo -archs "$binary"); do
      deps="$(otool -arch "$arch" -L "$binary" | tail -n +2 | awk '{print $1}')"
      for dep in $deps; do
        case "$dep" in
        /usr/lib/* | /System/Library/*) ;;
        @rpath/*.framework/*)
          dep_name="$(echo "$dep" | sed 's|^@rpath/\([^/]*\)\.framework/.*|\1|')"
          if ! echo "$bundled" | tr ' ' '\n' | grep -qx "$dep_name"; then
            echo "FAIL $name ($slice $arch) loads $dep, which is not in the archive"
            status=1
          fi
          ;;
        *)
          echo "FAIL $name ($slice $arch) loads $dep"
          status=1
          ;;
        esac
      done
    done
  done
done
[ "$status" = 0 ] && echo "ok every framework only loads system libraries and bundled frameworks"
exit "$status"
