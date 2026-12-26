import Foundation

/// Reads a video's tracks, codecs and duration with ffprobe.
public struct MediaProbe: Sendable {
    public var tools: ToolPaths

    public init(tools: ToolPaths) {
        self.tools = tools
    }

    /// Probes every input, side by side, and merges the results.
    public func probe(_ input: ResolvedInput) async throws -> MediaInfo {
        guard !input.inputs.isEmpty else { throw MediaProbeError.noInputs }
        let parts = try await withThrowingTaskGroup(of: (Int, MediaInfo).self) { group in
            for (position, item) in input.inputs.enumerated() {
                group.addTask { (position, try await probe(item, at: position)) }
            }
            return try await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return MediaInfo.merging(parts).keepingBestVariant(audioIsSeparate: input.inputs.contains { $0.manifest == .dash })
    }

    private func probe(_ item: ResolvedInput.Input, at position: Int) async throws -> MediaInfo {
        var arguments = ["-v", "error", "-print_format", "json", "-show_format", "-show_streams"]
        if item.manifest == .dash {
            // The first packet says whether the video is encrypted (see `FFprobeParser.parse`).
            arguments += ["-show_packets", "-read_intervals", "%+#1"]
        }
        arguments += item.ffmpegOptions + [item.ffmpegLocation]
        let result = try await ProcessRunner.run(tools.ffprobe, arguments: arguments)
        guard result.status == 0 else {
            throw MediaProbeError.ffprobeFailed(status: result.status, message: Redaction.summary(of: result.stderr))
        }
        return try FFprobeParser.parse(result.stdout, input: position)
    }
}
