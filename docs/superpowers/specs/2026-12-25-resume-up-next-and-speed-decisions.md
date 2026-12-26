# Paper Plane — Resume, Up Next and speed (decisions)

**Date:** 2026-12-25
**Builds on:** the design spec (2026-10-15) and the wider native playback design (2026-10-17), which had put off Deno and more browsers.

## Watching

1. **History is a private file.** Up to 100 videos in `history.json`, readable only by the owner's account. It stores files and page links, never cookies or headers. Videos sent from the browser aren't kept: a stream's address expires, and a page may need the browser's login.
2. **The next episode comes from the file's name and folder**, never from the internet. Videos the owner queued go first.
3. **The next video is prepared 90 seconds before the end.** AVPlayer's item is swapped, never cleared, because clearing it drops the AirPlay route.
4. **Subtitle timing restarts the session** once the owner stops pressing for 0.7 s, since the TV has already fetched the old subtitles.

## Speed

5. **Skips settle for 0.18 s**, so a burst of presses makes one jump.
6. **A copied local file starts from the keyframe before the jump** and says where to begin. At most 30 s and 48 MB may come before that point.
7. **Twelve seconds of video are enough to start**, or less after 1.5 s if it's made faster than it plays. Segments are 2 s for everything; a copied video is only cut at its own keyframes.
8. **Decoding stays in software.** Reaching a jump point took about twice as long with the hardware decoder. Encoding uses the hardware.
9. **Videos with no sound get a silent track.** Without one, the silent 4K test clip never started.
10. **Downloads get time when the TV is busy.** After the proxy holds a download back for the TV, it lets it run at least three times as long. With 12 s in hand a hold can last 20 s, otherwise 3 s. What the TV fetches has video priority on the Wi-Fi.

Seconds until the player is ready, on one Mac with the same clips:

| | Open, before | Open, now | Jump, before | Jump, now |
|---|---|---|---|---|
| H.264 1080p, copied | 0.68 | 0.41 | 0.57 | 0.18 |
| VP9 1080p, encoded | 1.95 | 0.96 | 2.10 | 1.06 |
| VP9 4K, no sound | never (36+) | 1.82 | never (36+) | 2.17 |
| A slow site | 2.19 | 1.76 | 2.06 | 1.77 |

These leave out the TV's own time to fetch and show the picture.

## Tools and browsers

11. **yt-dlp ships as a folder, not one file.** The single file unpacked itself on every run, 4 to 7 s each time; the folder takes about 0.25 s after its first run.
12. **Deno ships with the app**, pinned and checked against a SHA-256. It keeps its own entitlements, which its JIT needs. The app grows to about 267 MB.
13. **Edge, Arc and Vivaldi reuse the extension.** Firefox and Safari are left for later, at the owner's request.

## On the TV

What the Sony showed (docs/sony-test-results.md, "Resume, Up Next and speed"):

14. **Sound and picture begin together in every session.** The keyframe a copied video will start on is found first, by the same seek, and the sound is lined up with it. Only a film whose sound is copied from the same file can skip that step.
15. **YouTube is asked for 10 MB at a time**, as yt-dlp's `http_chunk_size` says (Milestone 4 had put this off). The proxy follows the redirects itself, each through the same checks, and keeps the first megabyte from each place it asked for, since ffprobe and ffmpeg read the same places one after another.
16. **A video ends 0.4 s early**, so the TV's AirPlay session is still open for the next one.
17. **Skips stay within what the TV knows of.** Past that a new session starts.
18. **A TV that ran out is started again** where it stopped, once it had got going: just after a skip it reports the beginning of the session too.
