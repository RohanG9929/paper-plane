#!/bin/sh
# Xcode build phase for the app: copies the bundled ffmpeg and ffprobe (scripts/build-ffmpeg.sh) and
# Deno (scripts/fetch-deno.sh) into Paper Plane.app/Contents/Helpers/, and yt-dlp with its version
# (scripts/fetch-yt-dlp.sh) into Contents/Resources/.
# - Debug builds without ffmpeg fall back to Homebrew's; Release builds refuse, so a shipped app
#   always carries its own.
# - Builds without yt-dlp warn: the app then fetches it from GitHub the first time a page needs it
#   (a development build may use Homebrew's), and scripts/make-release.sh refuses to package one.
#   The same goes for Deno, though the app never fetches that.
set -eu
SOURCE="$SRCROOT/../vendor/ffmpeg/bin"
YTDLP="$SRCROOT/../vendor/yt-dlp"
DENO="$SRCROOT/../vendor/deno"
DEST="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
SIGN="${EXPANDED_CODE_SIGN_IDENTITY:--}"
mkdir -p "$DEST" # the browser helper lives there too

# Copies $1 to $2 and signs it (with codesign's options in $3, if any), unless it's unchanged since the last build. Signing changes the
# copy, so it's compared with the source kept from last time, outside the app.
SEEN="${DERIVED_FILE_DIR:-$TARGET_TEMP_DIR}/embedded-tools"
mkdir -p "$SEEN"
embed() {
  name="$(basename "$2")"
  if [ ! -x "$2" ] || ! cmp -s "$1" "$SEEN/$name"; then
    cp -f "$1" "$2"
    # shellcheck disable=SC2086 # several options, none with a space
    codesign --force --sign "$SIGN" ${3:-} "$2"
    cp -f "$1" "$SEEN/$name"
  fi
}

if [ -x "$SOURCE/ffmpeg" ] && [ -x "$SOURCE/ffprobe" ]; then
  for tool in ffmpeg ffprobe; do
    embed "$SOURCE/$tool" "$DEST/$tool"
  done
elif [ "$CONFIGURATION" = Release ]; then
  echo "error: vendor/ffmpeg/bin is missing. Run scripts/build-ffmpeg.sh first."
  exit 1
else
  echo "warning: vendor/ffmpeg/bin is missing, so this build uses Homebrew's ffmpeg. Run scripts/build-ffmpeg.sh."
  rm -f "$DEST/ffmpeg" "$DEST/ffprobe"
fi

# Deno makes machine code as it runs, which macOS allows only a program signed as saying so.
if [ -x "$DENO/deno" ]; then
  embed "$DENO/deno" "$DEST/deno" "--preserve-metadata=entitlements,flags,runtime"
else
  echo "warning: vendor/deno is missing, so this build plays fewer YouTube videos. Run scripts/fetch-deno.sh."
  rm -f "$DEST/deno"
fi

# yt-dlp is a folder of a program, its libraries and their data. It goes among the resources: macOS
# takes everything in Helpers/ for code to sign, and a data file there stops the whole app signing.
RESOURCES="$TARGET_BUILD_DIR/${UNLOCALIZED_RESOURCES_FOLDER_PATH:-$CONTENTS_FOLDER_PATH/Resources}"
mkdir -p "$RESOURCES"
if [ -x "$YTDLP/yt-dlp/yt-dlp_macos" ] && [ -f "$YTDLP/VERSION" ]; then
  if ! cmp -s "$YTDLP/VERSION" "$RESOURCES/yt-dlp.version" || ! [ -x "$RESOURCES/yt-dlp/yt-dlp_macos" ]; then
    rm -rf "$RESOURCES/yt-dlp"
    ditto "$YTDLP/yt-dlp" "$RESOURCES/yt-dlp"
    # They come signed ad hoc, which is all an ad hoc build needs. For a real identity each is signed
    # again, as notarizing asks, on a copy: in place, codesign takes the Python in its framework's
    # folder for the framework itself, whose links the zip turned into files.
    if [ "$SIGN" != - ]; then
      find "$RESOURCES/yt-dlp" -type f \( -name '*.so' -o -name '*.dylib' -o -name Python -o -name yt-dlp_macos \) |
        while IFS= read -r program; do
          cp -f "$program" "$SEEN/signing"
          codesign --force --sign "$SIGN" --identifier "$(basename "$program")" "$SEEN/signing"
          cp -f "$SEEN/signing" "$program"
        done
      rm -f "$SEEN/signing"
    fi
    cp -f "$YTDLP/VERSION" "$RESOURCES/yt-dlp.version"
  fi
else
  echo "warning: vendor/yt-dlp is missing, so this build has no yt-dlp of its own. Run scripts/fetch-yt-dlp.sh."
  rm -rf "$RESOURCES/yt-dlp"
  rm -f "$RESOURCES/yt-dlp.version"
fi
rm -f "$DEST/yt-dlp" "$DEST/yt-dlp.version" # where builds before this change put them
