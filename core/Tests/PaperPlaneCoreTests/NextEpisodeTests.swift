import Foundation
import Testing
@testable import PaperPlaneCore

struct NextEpisodeTests {
    @Test(arguments: [
        ("Show.S01E01.1080p.mkv", ["Show.S01E02.1080p.mkv", "Show.S01E03.1080p.mkv"], "Show.S01E02.1080p.mkv"),
        ("Show s1e9 Nine.mkv", ["Show s1e10 Ten.mp4", "Show s1e11.mkv"], "Show s1e10 Ten.mp4"),
        ("Show 1x02.avi", ["Show 1x03.avi", "Show 1x01.avi"], "Show 1x03.avi"),
        // Two episodes in one file; a missing one; the season's end.
        ("Show S01E01E02.mkv", ["Show S01E02.mkv", "Show S01E03.mkv"], "Show S01E03.mkv"),
        ("Show S01E01.mkv", ["Show S01E03.mkv", "Show S02E01.mkv"], "Show S01E03.mkv"),
        ("Show S01E08.mkv", ["Show S02E01.mkv", "Show S02E02.mkv", "Show S01E01.mkv"], "Show S02E01.mkv"),
        // The version most like this one, and never the sample.
        ("Show.S01E01.720p.mkv", ["Show.S01E02.1080p.mkv", "Show.S01E02.720p.mkv", "Show.S01E02.sample.mkv"], "Show.S01E02.720p.mkv"),
        ("Holiday Part 1.mov", ["Holiday Part 2.mov", "Holiday Part 3.mov"], "Holiday Part 2.mov"),
        ("01 Pilot.mkv", ["02 The Heist.mkv", "03 Home.mkv"], "02 The Heist.mkv"),
        ("09 Nine.mkv", ["10 Ten.mkv", "08 Eight.mkv"], "10 Ten.mkv"),
        ("Show - 101 - One.mkv", ["Show - 102 - Two.mkv"], "Show - 102 - Two.mkv"),
        ("[Group] Show - 03 [1080p].mkv", ["[Group] Show - 04 [1080p].mkv", "[Group] Show - 05 [1080p].mkv"], "[Group] Show - 04 [1080p].mkv"),
    ])
    func findsTheNextOne(current: String, others: [String], next: String) {
        #expect(NextEpisode.name(after: current, among: others + [current]) == next)
        #expect(NextEpisode.name(after: current, among: others.reversed() + [current]) == next)
    }

    @Test(arguments: [
        ("Show S01E02.mkv", ["Show S01E01.mkv", "Other S01E03.mkv", "Show S01E03.srt", "._Show S01E03.mkv"]),
        ("12 Angry Men.mkv", ["13 Assassins.mkv"]),
        ("12.Angry.Men.1957.mkv", ["13.Assassins.2010.mkv"]),
        ("Film 2019.mkv", ["Film 2020.mkv"]), // a year
        ("IMG_1234.mov", ["IMG_1235.mov"]), // a camera
        ("Holiday.mov", ["Wedding.mov"]),
        ("Holiday Part 1.mov", ["Holiday Part 3.mov"]),
    ])
    func leavesAnythingUncertain(current: String, others: [String]) {
        #expect(NextEpisode.name(after: current, among: others + [current]) == nil)
    }

    @Test func looksInTheVideosFolder() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A S01E01.mkv", "A S01E02.mkv"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        #expect(NextEpisode.after(folder.appendingPathComponent("A S01E01.mkv"))?.lastPathComponent == "A S01E02.mkv")
        #expect(NextEpisode.after(folder.appendingPathComponent("A S01E02.mkv")) == nil)
        #expect(NextEpisode.after(URL(string: "https://example.com/A S01E01.mkv".replacing(" ", with: "%20"))!) == nil)
    }
}
