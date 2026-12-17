#!/usr/bin/env bash
# Builds "Bare Minimac.app" (with the bareminimac CLI inside it) into ./build.
#
#   scripts/build-app.sh [debug|release] [extra swift build arguments…]
#
# Extra arguments are passed to `swift build`, e.g. Homebrew's std_swift_args.
set -euo pipefail
cd "$(dirname "$0")/.."

configuration="${1:-release}"
case "$configuration" in debug|release) ;; *) echo "usage: $0 [debug|release] [swift build args…]" >&2; exit 64 ;; esac
shift $(( $# > 0 ? 1 : 0 ))
swift_args=(-c "$configuration" "$@")

version="$(sed -nE 's/.*static let current = "([^"]+)".*/\1/p' Sources/BareMinimacCore/Version.swift)"
[[ -n "$version" ]] || { echo "could not read version from Version.swift" >&2; exit 1; }

swift build "${swift_args[@]}" --product BareMinimac
swift build "${swift_args[@]}" --product bareminimac-cli
bin_dir="$(swift build "${swift_args[@]}" --show-bin-path)"

app="build/Bare Minimac.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $version" "$app/Contents/Info.plist"
cp "$bin_dir/BareMinimac" "$app/Contents/MacOS/BareMinimac"
cp "$bin_dir/bareminimac-cli" "$app/Contents/Helpers/bareminimac"

# Ad-hoc signature: enough to run on the machine that built it. Sign inside-out.
codesign --force --sign - --options runtime "$app/Contents/Helpers/bareminimac"
codesign --force --sign - --options runtime "$app"
echo "Built $app ($version)"
