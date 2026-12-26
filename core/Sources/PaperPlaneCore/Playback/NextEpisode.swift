import Foundation

/// The episode that follows a video in its folder, by the usual ways of naming them: `S01E02`,
/// `1x02`, or names that count (`Show - 02 - Title`). Anything less certain is no episode at all:
/// starting the wrong film is worse than stopping.
public enum NextEpisode {
    /// The file after `file`, or nil when there's none or its folder can't be read.
    public static func after(_ file: URL) -> URL? {
        guard file.isFileURL else { return nil }
        let folder = file.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return name(after: file.lastPathComponent, among: names).map { folder.appendingPathComponent($0) }
    }

    static func name(after current: String, among names: [String]) -> String? {
        let others = names.filter { name in
            name != current && !name.hasPrefix(".") && VideoFiles.isVideo(extension: (name as NSString).pathExtension)
                && isSample(name) == isSample(current)
        }
        if let episode = Episode(current) {
            return next(after: episode, named: current, among: others)
        }
        return nextByNumber(after: current, among: others)
    }

    /// The short previews some downloads come with.
    private static func isSample(_ name: String) -> Bool {
        name.lowercased().split { !$0.isLetter }.contains("sample")
    }

    // MARK: - S01E02

    struct Episode: Equatable {
        /// What comes before the number, letters and digits only.
        var show: String
        var season: Int
        /// The last one, in a file that holds several.
        var number: Int

        init?(_ name: String) {
            let stem = (name as NSString).deletingPathExtension
            let numbered = /(?i)(?:^|[^a-z0-9])s(\d{1,2})[ ._-]*e(\d{1,3})(?:[ ._-]*e(\d{1,3}))*/
            let crossed = /(?i)(?:^|[^a-z0-9])(\d{1,2})x(\d{2,3})(?![0-9])/
            if let match = stem.firstMatch(of: numbered), let season = Int(match.1), let number = Int(match.3 ?? match.2) {
                self.init(show: stem[..<match.range.lowerBound], season: season, number: number)
            } else if let match = stem.firstMatch(of: crossed), let season = Int(match.1), let number = Int(match.2) {
                self.init(show: stem[..<match.range.lowerBound], season: season, number: number)
            } else {
                return nil
            }
        }

        private init(show: Substring, season: Int, number: Int) {
            self.show = show.lowercased().filter { $0.isLetter || $0.isNumber }
            self.season = season
            self.number = number
        }
    }

    /// The nearest later episode of the season, or the first of the next season.
    private static func next(after current: Episode, named name: String, among others: [String]) -> String? {
        let later = others.compactMap { other in Episode(other).map { (name: other, episode: $0) } }.filter {
            $0.episode.show == current.show
                && ($0.episode.season == current.season && $0.episode.number > current.number
                    || $0.episode.season == current.season + 1)
        }
        guard let first = later.map({ ($0.episode.season, $0.episode.number) }).min(by: <) else { return nil }
        return best(later.filter { ($0.episode.season, $0.episode.number) == first }.map(\.name), like: name)
    }

    // MARK: - Names that count

    private static func nextByNumber(after current: String, among others: [String]) -> String? {
        let own = parts(current)
        let named = others.map { (name: $0, parts: parts($0)) }
        // The same name but for one number, which is one more: "Part 1" and "Part 2".
        let twins = named.filter { other in
            guard other.parts.count == own.count else { return false }
            let differing = own.indices.filter { !own[$0].matches(other.parts[$0]) }
            return differing.count == 1 && own[differing[0]].isFollowed(by: other.parts[differing[0]])
        }
        if !twins.isEmpty {
            return best(twins.map(\.name), like: current)
        }
        // "01 Pilot" and "02 The Heist": names of their own after the number. "12 Angry Men" mustn't
        // lead to "13 Assassins", so the numbers have to look like a series.
        guard let position = own.firstIndex(where: \.isCount) else { return nil }
        let series = named.filter { other in
            other.parts.count > position && other.parts[position].isCount
                && zip(own[..<position], other.parts).allSatisfy { $0.matches($1) }
        }
        let numbers = [own[position]] + series.map { $0.parts[position] }
        let isPadded = numbers.count(where: { $0.text.hasPrefix("0") }) >= 2
        let after = own.dropFirst(position + 1).first?.text.drop(while: \.isWhitespace).first
        guard isPadded || after == "-" || after == ")" else { return nil }
        return best(series.filter { own[position].isFollowed(by: $0.parts[position]) }.map(\.name), like: current)
    }

    /// A run of digits, or of anything else.
    private struct Part {
        var text: Substring
        var number: Int?

        /// Short enough to count episodes: not a year, a resolution or a camera's file number.
        var isCount: Bool { number != nil && text.count <= 3 }

        func matches(_ other: Part) -> Bool {
            if let number { return number == other.number }
            return other.number == nil && text.lowercased() == other.text.lowercased()
        }

        func isFollowed(by other: Part) -> Bool {
            guard isCount, other.isCount, let number, let next = other.number else { return false }
            return next == number + 1
        }
    }

    private static func parts(_ name: String) -> [Part] {
        let stem = (name as NSString).deletingPathExtension[...]
        var parts: [Part] = []
        var rest = stem
        while let first = rest.first {
            let isDigit = first.isASCII && first.isNumber
            let run = rest.prefix { ($0.isASCII && $0.isNumber) == isDigit }
            parts.append(Part(text: run, number: isDigit ? Int(run) : nil))
            rest = rest[run.endIndex...]
        }
        return parts
    }

    /// Of several versions of one episode, the one named most like the current file.
    private static func best(_ names: [String], like current: String) -> String? {
        func likeness(_ name: String) -> Int {
            zip(name.lowercased().reversed(), current.lowercased().reversed()).prefix { $0 == $1 }.count
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.max { likeness($0) < likeness($1) }
    }
}
