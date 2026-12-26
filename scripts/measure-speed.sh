#!/bin/bash
# Measures the waits a viewer notices: opening a video and jumping in it, for a file that's only
# copied, ones that have to be converted (1080p and 4K), and a slow stand-in web site. Prints the
# median of three rounds, in seconds. Takes about a minute, and one more the first time to make its
# media in build/speed. Compare runs on the same Mac, with little else running.
# Needs scripts/build-ffmpeg.sh, and Homebrew's ffmpeg (brew install ffmpeg) for the media.
# Usage: scripts/measure-speed.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export PAPERPLANE_FFMPEG="$PWD/vendor/ffmpeg/bin/ffmpeg" PAPERPLANE_FFPROBE="$PWD/vendor/ffmpeg/bin/ffprobe"
[[ -x "$PAPERPLANE_FFMPEG" && -x "$PAPERPLANE_FFPROBE" ]] || { echo "error: run scripts/build-ffmpeg.sh first" >&2; exit 1; }

MEDIA=build/speed
if [[ ! -f "$MEDIA/done" ]]; then
  echo "Making the media…"
  rm -rf "$MEDIA"
  mkdir -p "$MEDIA/hls"
  make() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
  # Ten seconds of each, with noise so its bitrate is a film's, then repeated without encoding again.
  picture() { echo "testsrc2=size=$1:rate=24:duration=10,noise=alls=14:allf=t"; }
  tone="sine=frequency=440:sample_rate=48000:duration=10"
  make -f lavfi -i "$(picture 1920x1080)" -f lavfi -i "$tone" -c:v libx264 -preset veryfast -b:v 8M -maxrate 8M -bufsize 8M \
    -pix_fmt yuv420p -g 48 -c:a aac -ac 2 "$MEDIA/h264.mp4" &
  make -f lavfi -i "$(picture 1920x1080)" -f lavfi -i "$tone" -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -b:v 6M \
    -pix_fmt yuv420p -g 120 -c:a libopus -ac 2 "$MEDIA/vp9.webm" &
  make -f lavfi -i "$(picture 3840x2160)" -f lavfi -i "$tone" -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -tile-columns 2 \
    -b:v 15M -pix_fmt yuv420p -g 120 -c:a libopus -ac 2 "$MEDIA/vp9-4k.webm" &
  for job in $(jobs -p); do wait "$job"; done
  make -stream_loop 11 -i "$MEDIA/h264.mp4" -c copy "$MEDIA/copy1080.mkv"
  make -stream_loop 11 -i "$MEDIA/vp9.webm" -c copy "$MEDIA/vp9_1080.webm"
  make -stream_loop 11 -i "$MEDIA/vp9-4k.webm" -c copy "$MEDIA/vp9_4k.webm"
  make -stream_loop 35 -i "$MEDIA/h264.mp4" -c copy -f hls -hls_time 6 -hls_playlist_type vod \
    -hls_segment_filename "$MEDIA/hls/s%03d.ts" "$MEDIA/hls/index.m3u8"
  touch "$MEDIA/done"
fi

port="$(mktemp)"
python3 scripts/slow-site.py "$MEDIA/hls" > "$port" &
site=$!
disown "$site" # stopped at the end without a "Terminated" line
trap 'kill "$site" 2>/dev/null; rm -f "$port"' EXIT
until [[ -s "$port" ]]; do sleep 0.1; done
export PAPERPLANE_SPEED_MEDIA="$PWD/$MEDIA" PAPERPLANE_SPEED_SITE="http://127.0.0.1:$(cut -d ' ' -f 2 "$port")/index.m3u8"
log=build/speed.log
if ! scripts/test-core.sh --filter SpeedTests > "$log" 2>&1; then
  grep -E "error:|recorded an issue" "$log" >&2 || tail -20 "$log" >&2
  exit 1
fi
sed -n 's/^SPEED //p' "$log"
