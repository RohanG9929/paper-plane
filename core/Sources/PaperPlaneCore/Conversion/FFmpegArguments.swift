import Foundation

/// What every ffmpeg run starts with: no banner, no stdin, no progress, errors only.
let ffmpegQuietArguments = ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error"]

/// The names ffmpeg writes in a session folder and Paper Plane reads back.
enum HLSFileNames {
    static let mediaPlaylist = "index.m3u8"
    static let initSegment = "init.mp4"
    static let segmentPattern = "seg_%05d.m4s"
    /// The text subtitles to burn in, as WebVTT on the session's timeline.
    static let burnInSubtitles = "burn-in.vtt"
}

extension ResolvedInput {
    /// Every input's options, seek and `-i`, in order.
    func ffmpegInputArguments(seek: Double) -> [String] {
        inputs.flatMap { $0.ffmpegInputArguments(seek: seek) }
    }
}

extension ResolvedInput.Input {
    /// This input's options, a seek when `seek` > 0 (before `-i`, so ffmpeg jumps straight
    /// there), and `-i`.
    func ffmpegInputArguments(seek: Double) -> [String] {
        ffmpegOptions + (seek > 0 ? ["-ss", String(format: "%.3f", seek)] : []) + ["-i", ffmpegLocation]
    }
}

extension ConversionPlan {
    /// HLS segment length target, in seconds. Short ones have the TV playing sooner: it can start
    /// once it has two, and after a skip it has less to fetch. A copied video is only cut at its own
    /// keyframes, so its segments may be longer (docs/sony-test-results.md, "Resume, Up Next and speed").
    static let segmentSeconds = 2

    /// HDR → SDR tone mapping chain. Needs an ffmpeg built with zimg (`zscale`).
    static let toneMapFilter =
        "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,"
        + "zscale=t=bt709:m=bt709:r=tv,format=yuv420p"

    /// The ffmpeg command line (without the executable) that writes this plan as an HLS
    /// event playlist (`index.m3u8`, `init.mp4`, `seg_00000.m4s`, …) into `output`,
    /// starting `start` seconds into the media. A `trim` drops every packet, on every track,
    /// before that time, so a hidden lead-in never reaches the TV (`Transcoder.leadInStart`).
    ///
    /// Copied video begins at the keyframe before `start`. Given as `keyframe`, the sound begins there
    /// too, wherever it comes from.
    public func ffmpegArguments(input: ResolvedInput, start: Double, output: URL, trim: Double? = nil,
                                keyframe: Double? = nil) -> [String] {
        // No -hwaccel: on every core ffmpeg's own decoders reach a place between keyframes twice as
        // fast as the Mac's video decoder, and the encoder is what limits the rest.
        var args = ffmpegQuietArguments
        if let keyframe {
            args += input.inputs.enumerated().flatMap { index, file in
                // The video's own file is sought just as it was to find the keyframe: a time near that
                // can land on the one before. All of it then counts from the keyframe.
                index == video.input
                    ? ["-noaccurate_seek", "-itsoffset", String(format: "%.6f", start - keyframe)] + file.ffmpegInputArguments(seek: start)
                    : file.ffmpegInputArguments(seek: keyframe)
            }
        } else {
            args += input.ffmpegInputArguments(seek: start)
        }
        if audio == nil {
            // Apple's player never starts a stream that has no sound at all, so it gets silence.
            args += ["-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"]
        }

        var filters = burnIn == .text ? ["subtitles=f=\(HLSFileNames.burnInSubtitles)"] : []
        if case .encode(let encode) = videoAction, encode.toneMapToSDR {
            // Tone-map before drawing subtitles, so they keep their own colours.
            filters.insert(Self.toneMapFilter, at: 0)
        }
        if case .picture(let subtitles) = burnIn {
            // The video's own filters first, the subtitles scaled from their own canvas (1080p
            // even on 4K discs) to the video's size, then laid on top.
            var graph = ""
            var base = "[\(video.mapSpecifier)]"
            if !filters.isEmpty {
                graph += base + filters.joined(separator: ",") + "[base];"
                base = "[base]"
            }
            var overlay = "[\(subtitles.mapSpecifier)]"
            if let videoSize {
                graph += overlay + "scale=\(videoSize.width):\(videoSize.height)[subtitles];"
                overlay = "[subtitles]"
            }
            args += ["-filter_complex", graph + base + overlay + "overlay=eof_action=pass[video]", "-map", "[video]"]
        } else {
            args += ["-map", video.mapSpecifier]
            if !filters.isEmpty {
                args += ["-vf", filters.joined(separator: ",")]
            }
        }
        if let audio {
            args += ["-map", audio.mapSpecifier]
        } else {
            args += ["-map", "\(input.inputs.count):0", "-shortest"]
        }
        if keyframe != nil {
            args += ["-copypriorss:a", "0"] // copied sound from before it, where its own file could only begin earlier
        }
        args += ["-map_chapters", "-1"]
        if let trim {
            args += ["-ss", String(format: "%.6f", trim)]
        }
        args += videoArguments()
        args += audioArguments()
        args += ["-max_muxing_queue_size", "4096"]
        args += [
            "-f", "hls",
            "-hls_time", String(Self.segmentSeconds),
            "-hls_playlist_type", "event",
            "-hls_segment_type", "fmp4",
            "-hls_fmp4_init_filename", HLSFileNames.initSegment,
            "-hls_segment_filename", output.appendingPathComponent(HLSFileNames.segmentPattern).path,
            "-hls_flags", "independent_segments+temp_file",
            "-start_number", "0",
            output.appendingPathComponent(HLSFileNames.mediaPlaylist).path,
        ]
        return args
    }

    private func videoArguments() -> [String] {
        switch videoAction {
        case .copy(.hevc):
            return ["-c:v", "copy", "-tag:v", "hvc1"]
        case .copy:
            return ["-c:v", "copy"]
        case .encode(let encode):
            var args: [String]
            switch (encode.encoder, encode.keepHDR) {
            case (.h264, _):
                args = ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-pix_fmt", "nv12"]
            case (.hevc, nil):
                args = ["-c:v", "hevc_videotoolbox", "-tag:v", "hvc1", "-profile:v", "main", "-pix_fmt", "nv12"]
            case (.hevc, let hdr?):
                args = ["-c:v", "hevc_videotoolbox", "-tag:v", "hvc1", "-profile:v", "main10", "-pix_fmt", "p010le",
                        "-color_primaries", "bt2020", "-colorspace", "bt2020nc",
                        "-color_trc", hdr == .pq ? "smpte2084" : "arib-std-b67"]
            }
            args += [
                "-allow_sw", "1",
                "-prio_speed", "1", // about 1.7 times as fast at 4K
                "-b:v", String(encode.bitrate),
                "-g", String(Int((frameRate ?? 60).rounded(.up)) * Self.segmentSeconds),
                "-force_key_frames", "expr:gte(t,n_forced*\(Self.segmentSeconds))",
            ]
            return args
        }
    }

    /// Whether ffmpeg, seeking to a time between copied video's keyframes, starts the sound where it
    /// starts the picture: at the keyframe before. Only when it copies both from one file.
    var soundFollowsPicture: Bool {
        guard case .copy = audioAction else { return false }
        return audio?.input == video.input
    }

    /// Silence up to the first sound, when that comes after the picture: a TV starts both together,
    /// whatever their timestamps say.
    static let soundFromTheStart = ["-af", "aresample=async=1:first_pts=0"]

    private func audioArguments() -> [String] {
        switch audioAction {
        case nil: return ["-c:a", "aac", "-b:a", "64k"] // the silence
        // AAC from MPEG-TS has ADTS headers fMP4 can't hold; the filter passes other AAC through.
        case .copy(.aac): return ["-c:a", "copy", "-bsf:a", "aac_adtstoasc"]
        case .copy: return ["-c:a", "copy"]
        case .eac3Surround: return Self.soundFromTheStart + ["-c:a", "eac3", "-b:a", "640k", "-ac", "6"]
        case .aacStereo: return Self.soundFromTheStart + ["-c:a", "aac", "-b:a", "192k", "-ac", "2"]
        }
    }
}
