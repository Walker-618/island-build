#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
  echo 'A real iOS device build requires macOS and Xcode.' >&2
  exit 1
fi
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root/src/desktop"
flutter pub get --enforce-lockfile
flutter build ios --release --no-codesign --no-pub

app="$PWD/build/ios/iphoneos/Runner.app"
test -d "$app"
platform=$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformName' "$app/Info.plist")
test "$platform" = iphoneos
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
/usr/bin/file "$app/$executable" | grep -q arm64

build_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
stage="$(mktemp -d "$build_temp/lanchat-ipa.XXXXXX")"
mkdir -p "$stage/Payload" "$project_root/releases"
ditto "$app" "$stage/Payload/Runner.app"
filename="Island-$version-ios-unsigned.ipa"
output="$project_root/releases/$filename"
if [[ -e "$output" ]]; then
  echo 'Output already exists; use a fresh build workspace.' >&2
  exit 1
fi
cd "$stage"
zip -qry "$output" Payload
cd "$project_root/releases"
shasum -a 256 "$filename" > "$filename.sha256"
echo 'Created a real arm64 iPhone application package. It still requires valid local signing.'
