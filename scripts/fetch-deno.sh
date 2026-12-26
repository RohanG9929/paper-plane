#!/bin/bash
# Fetches Deno into vendor/deno/ for the app to ship: yt-dlp runs YouTube's own JavaScript in it to
# find the video's address. A pinned release, checked against the SHA-256 below, which is GitHub's
# for that file. The build copies it into the app. Unlike yt-dlp it stays as it is until the next
# version of the app: any recent Deno will do.
# To move to another release, set both values from https://github.com/denoland/deno/releases.
# Usage: scripts/fetch-deno.sh
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=2.9.10
SHA256=ca251cc3a3e5372d6e3e45fe897f618b85b810996d23397d5c07c2581e7d0b85
ASSET=deno-aarch64-apple-darwin.zip
DEST=vendor/deno

if [[ -x "$DEST/deno" && "$(cat "$DEST/VERSION" 2>/dev/null)" == "$VERSION" ]]; then
  echo "Deno $VERSION is already in $DEST"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 600 \
  --max-filesize 209715200 -H "User-Agent: Paper Plane" -o "$WORK/$ASSET" \
  "https://github.com/denoland/deno/releases/download/v$VERSION/$ASSET"
ACTUAL="$(shasum -a 256 "$WORK/$ASSET" | awk '{ print $1 }')"
if [[ "$ACTUAL" != "$SHA256" ]]; then
  echo "error: $ASSET of Deno $VERSION doesn't match its SHA-256" >&2
  exit 1
fi
ditto -x -k "$WORK/$ASSET" "$WORK/unpacked"
"$WORK/unpacked/deno" --version > /dev/null

mkdir -p "$DEST"
install -m 0755 "$WORK/unpacked/deno" "$DEST/deno.new"
mv -f "$DEST/deno.new" "$DEST/deno"
echo "$VERSION" > "$DEST/VERSION"
echo "Deno $VERSION is in $DEST"
