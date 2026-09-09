#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
configuration="${1:-release}"
if [[ "$configuration" != "debug" && "$configuration" != "release" ]]; then
  echo "Usage: bash build.sh [debug|release]" >&2
  exit 2
fi
swift build -c "$configuration" --product Honeycrisp
binary_directory="$(swift build -c "$configuration" --show-bin-path)"
if [[ "$configuration" == "debug" ]]; then
  app_path="$PWD/build/Debug/Honeycrisp.app"
else
  app_path="$PWD/build/Honeycrisp.app"
fi
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources" "$PWD/.build/AppIcon.iconset"
binary_stage="$(mktemp "$app_path/Contents/MacOS/.Honeycrisp.XXXXXX")"
cp -p "$binary_directory/Honeycrisp" "$binary_stage"
mv -f "$binary_stage" "$app_path/Contents/MacOS/Honeycrisp"
test -x "$app_path/Contents/MacOS/Honeycrisp"
cp Resources/Info.plist "$app_path/Contents/Info.plist"
if [[ "$configuration" == "debug" ]]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.yokai.Honeycrisp.debug' "$app_path/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Honeycrisp Debug' "$app_path/Contents/Info.plist"
fi
swift -module-cache-path "$PWD/.build/IconModuleCache" scripts/MakeIcon.swift "$PWD/.build/AppIcon.iconset"
iconutil -c icns "$PWD/.build/AppIcon.iconset" -o "$app_path/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app_path"
codesign --verify --strict "$app_path"
echo "Built $app_path"
