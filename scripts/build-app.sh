#!/bin/sh
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_directory=$(dirname "$script_directory")
output_directory="$project_directory/dist"
application="$output_directory/F1 Live.app"
x86_64_scratch_directory="$project_directory/.build/release-x86_64"

cd "$project_directory"
"$script_directory/generate-icon.sh"
swift build -c release --arch arm64
arm64_binary_directory=$(swift build -c release --arch arm64 --show-bin-path)
# Swift Build uses the same output directory for both architectures by default.
swift build -c release --arch x86_64 --scratch-path "$x86_64_scratch_directory"
x86_64_binary_directory=$(swift build -c release --arch x86_64 --scratch-path "$x86_64_scratch_directory" --show-bin-path)

if [ -d "$application" ]; then
  rm -rf "$application"
fi
mkdir -p "$application/Contents/MacOS" "$application/Contents/Frameworks" "$application/Contents/Resources/Circuits"
lipo -create \
  "$arm64_binary_directory/F1Live" \
  "$x86_64_binary_directory/F1Live" \
  -output "$application/Contents/MacOS/F1Live"
cp "$project_directory/Sources/F1Live/Resources/Info.plist" "$application/Contents/Info.plist"
ditto "$arm64_binary_directory/Sparkle.framework" "$application/Contents/Frameworks/Sparkle.framework"
cp "$project_directory/.build/checkouts/Sparkle/LICENSE" "$application/Contents/Resources/Sparkle-LICENSE.txt"
cp "$project_directory/ATTRIBUTIONS.md" "$application/Contents/Resources/ATTRIBUTIONS.md"
cp "$project_directory/Sources/F1Live/Resources/AppIcon.icns" "$application/Contents/Resources/AppIcon.icns"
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
codesign --verify --deep --strict --verbose=2 "$application"
"$application/Contents/MacOS/F1Live" --self-test
printf 'Built %s\n' "$application"
