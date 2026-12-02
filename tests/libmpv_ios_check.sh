#!/bin/sh
# Usage: tests/libmpv_ios_check.sh <dir with the iOS *.xcframework> <device UDID>
#
# Run after building mk-out-archive-xcframeworks-ios-universal-video-full and
# extracting the archive. <device UDID> is either
# - a booted simulator (xcrun simctl boot <UDID>): the check runs as a plain
#   executable via simctl spawn; or
# - a connected iPhone/iPad (xcrun devicectl list devices): the check is
#   wrapped in a minimal app (bundle ID app.vidzer.libmpvcheck), signed with
#   $SIGN_IDENTITY (codesign identity, e.g. its SHA-1) and the development
#   profile $PROVISIONING_PROFILE (a team wildcard profile that lists the
#   device), installed and launched with devicectl. The device must be
#   unlocked. Remove the app afterwards with
#   xcrun devicectl device uninstall app --device <UDID> app.vidzer.libmpvcheck
#
# Fails when:
# - any framework, in any slice, has undefined symbols resolved at runtime
#   ("dynamically looked up"): they only resolve if the app happens to load
#   the framework that defines them (patches/mpv-link-ios-frameworks.patch);
# - any slice loads a library that is neither a system one nor in the archive
#   (check_framework_deps.sh);
# - libmpv_ios_check.m fails or hangs: EAGL render contexts for gpu-next and
#   gpu, OSD text (Apple GL PBO uploads), playback through the ios-gl hwdec
#   interop and software decoding, mpv_terminate_destroy.
set -eu

DIR="$1"
DEVICE="$2"
OUT="$(mktemp -d)"
SOURCE="$(dirname "$0")/libmpv_ios_check.m"
FRAMEWORKS="-framework Mpv -framework OpenGLES -framework AVFoundation -framework CoreVideo -framework CoreMedia -framework VideoToolbox -framework Foundation"
BUNDLE_ID=app.vidzer.libmpvcheck

status=0
for slice in ios-arm64 ios-arm64_x86_64-simulator; do
  for framework in "$DIR"/*.xcframework; do
    name="$(basename "$framework" .xcframework)"
    binary="$framework/$slice/$name.framework/$name"
    for arch in $(lipo -archs "$binary"); do
      lookups="$(nm -arch "$arch" -m "$binary" | grep "dynamically looked up" || true)"
      if [ -n "$lookups" ]; then
        echo "FAIL $name ($slice $arch) has dynamically looked up symbols:"
        echo "$lookups"
        status=1
      fi
    done
  done
done
[ "$status" = 0 ] && echo "ok no dynamically looked up symbols"
sh "$(dirname "$0")/check_framework_deps.sh" "$DIR" || status=1

if xcrun simctl list devices | grep -q "$DEVICE"; then
  slice=ios-arm64_x86_64-simulator
  flags=""
  for framework in "$DIR"/*.xcframework; do
    flags="$flags -F$framework/$slice -Wl,-rpath,$framework/$slice"
  done
  # shellcheck disable=SC2086
  xcrun -sdk iphonesimulator clang -arch "$(uname -m)" -mios-simulator-version-min=15.0 \
    -fobjc-arc -Wno-deprecated-declarations $flags $FRAMEWORKS \
    -o "$OUT/libmpv_ios_check" "$SOURCE"
  perl -e 'alarm 120; exec @ARGV' xcrun simctl spawn "$DEVICE" "$OUT/libmpv_ios_check" || status=1
  exit "$status"
fi

: "${SIGN_IDENTITY:?set SIGN_IDENTITY to a codesigning identity}"
: "${PROVISIONING_PROFILE:?set PROVISIONING_PROFILE to a development profile}"
slice=ios-arm64
APP="$OUT/LibmpvCheck.app"
mkdir -p "$APP/Frameworks"
flags=""
for framework in "$DIR"/*.xcframework; do
  name="$(basename "$framework" .xcframework)"
  flags="$flags -F$framework/$slice"
  cp -R "$framework/$slice/$name.framework" "$APP/Frameworks/"
  codesign --force --sign "$SIGN_IDENTITY" "$APP/Frameworks/$name.framework"
done
# shellcheck disable=SC2086
xcrun -sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0 \
  -fobjc-arc -Wno-deprecated-declarations $flags $FRAMEWORKS \
  -Wl,-rpath,@executable_path/Frameworks -o "$APP/LibmpvCheck" "$SOURCE"

cat >"$APP/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>LibmpvCheck</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>LibmpvCheck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>MinimumOSVersion</key><string>15.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
</dict>
</plist>
EOF
cp "$PROVISIONING_PROFILE" "$APP/embedded.mobileprovision"
security cms -D -i "$PROVISIONING_PROFILE" >"$OUT/profile.plist"
TEAM="$(plutil -extract TeamIdentifier.0 raw "$OUT/profile.plist")"
cat >"$OUT/entitlements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>application-identifier</key><string>$TEAM.$BUNDLE_ID</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
  <key>get-task-allow</key><true/>
</dict>
</plist>
EOF
codesign --force --sign "$SIGN_IDENTITY" --entitlements "$OUT/entitlements.plist" "$APP"

xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null
perl -e 'alarm 180; exec @ARGV' xcrun devicectl device process launch --device "$DEVICE" \
  --console --terminate-existing "$BUNDLE_ID" | tee "$OUT/console.log" || status=1
# devicectl does not pass on the exit status of the app.
grep -q "^FAIL" "$OUT/console.log" && status=1
grep -q "mpv_terminate_destroy returned" "$OUT/console.log" || status=1
exit "$status"
