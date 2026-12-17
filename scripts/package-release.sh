#!/usr/bin/env bash
# Builds an Apple silicon (arm64) release and packs what the Homebrew formula installs:
#   dist/bareminimac-<version>.tar.gz   ("Bare Minimac.app" and README.md at the top level)
#   dist/checksums.txt
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh release --arch arm64
version="$(defaults read "$PWD/build/Bare Minimac.app/Contents/Info" CFBundleShortVersionString)"
archive="bareminimac-$version.tar.gz"

rm -rf dist
mkdir -p dist/stage
ditto "build/Bare Minimac.app" "dist/stage/Bare Minimac.app"
cp README.md dist/stage/
# More than one top-level entry, so Homebrew does not cd into the app bundle when unpacking.
COPYFILE_DISABLE=1 tar --no-xattrs -C dist/stage -czf "dist/$archive" "Bare Minimac.app" README.md
rm -rf dist/stage
(cd dist && shasum -a 256 "$archive" > checksums.txt)
cat dist/checksums.txt
