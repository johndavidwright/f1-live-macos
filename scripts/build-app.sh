#!/bin/sh
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_directory=$(dirname "$script_directory")
output_directory="$project_directory/dist"
application="$output_directory/F1 Live.app"

cd "$project_directory"
staging_directory=$(mktemp -d "${TMPDIR:-/tmp}/f1live-build.XXXXXX")
trap 'rm -rf "$staging_directory"' EXIT

# Swift 6.4's default build system can record the deployment target as the SDK version.
swift build --build-system native -c release --arch arm64
arm64_binary_directory=$(swift build --build-system native -c release --arch arm64 --show-bin-path)
cp "$arm64_binary_directory/F1Live" "$staging_directory/F1Live-arm64"
ditto "$arm64_binary_directory/Sparkle.framework" "$staging_directory/Sparkle.framework"

swift build --build-system native -c release --arch x86_64
x86_64_binary_directory=$(swift build --build-system native -c release --arch x86_64 --show-bin-path)
cp "$x86_64_binary_directory/F1Live" "$staging_directory/F1Live-x86_64"

if [ -d "$application" ]; then
  rm -rf "$application"
fi
mkdir -p "$application/Contents/MacOS" "$application/Contents/Frameworks" "$application/Contents/Resources/Circuits"
lipo -create \
  "$staging_directory/F1Live-arm64" \
  "$staging_directory/F1Live-x86_64" \
  -output "$application/Contents/MacOS/F1Live"
cp "$project_directory/Sources/F1Live/Resources/Info.plist" "$application/Contents/Info.plist"
ditto "$staging_directory/Sparkle.framework" "$application/Contents/Frameworks/Sparkle.framework"
sparkle_license="$project_directory/.build/checkouts/Sparkle/LICENSE"
if [ ! -f "$sparkle_license" ]; then
  sparkle_license=$(find "$project_directory/.build" -path '*/Sparkle/LICENSE' -print -quit)
fi
cp "$sparkle_license" "$application/Contents/Resources/Sparkle-LICENSE.txt"
cp "$project_directory/ATTRIBUTIONS.md" "$application/Contents/Resources/ATTRIBUTIONS.md"
"$script_directory/generate-icon.sh" "$application/Contents/Resources/AppIcon.icns"
cp "$project_directory/Sources/F1Live/Resources/Circuits/"*.svg "$application/Contents/Resources/Circuits/"
chmod 755 "$application/Contents/MacOS/F1Live"

if [ -n "${F1_CODE_SIGN_IDENTITY:-}" ] && [ "$F1_CODE_SIGN_IDENTITY" != "-" ]; then
  # Sign nested Sparkle components inside-out, retaining only the Downloader's
  # required sandbox entitlements. Use the same Developer ID for every release.
  sparkle="$application/Contents/Frameworks/Sparkle.framework"
  codesign --force --timestamp --options runtime --sign "$F1_CODE_SIGN_IDENTITY" "$sparkle/Versions/B/XPCServices/Installer.xpc"
  codesign --force --timestamp --options runtime --preserve-metadata=entitlements --sign "$F1_CODE_SIGN_IDENTITY" "$sparkle/Versions/B/XPCServices/Downloader.xpc"
  codesign --force --timestamp --options runtime --sign "$F1_CODE_SIGN_IDENTITY" "$sparkle/Versions/B/Autoupdate"
  codesign --force --timestamp --options runtime --sign "$F1_CODE_SIGN_IDENTITY" "$sparkle/Versions/B/Updater.app"
  codesign --force --timestamp --options runtime --sign "$F1_CODE_SIGN_IDENTITY" "$sparkle"
  codesign --force --timestamp --options runtime --sign "$F1_CODE_SIGN_IDENTITY" "$application"
else
  codesign --force --sign - "$application"
fi

lipo "$application/Contents/MacOS/F1Live" -verify_arch arm64
lipo "$application/Contents/MacOS/F1Live" -verify_arch x86_64
lipo "$application/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" -verify_arch arm64
lipo "$application/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" -verify_arch x86_64
codesign --verify --deep --strict --verbose=2 "$application"
"$application/Contents/MacOS/F1Live" --self-test
printf 'Built %s\n' "$application"
