import Foundation
import Testing
@testable import FlickCore

/// Real traces recorded on the iPhone with the Motion Lab (Settings › Developer, Debug builds) and
/// copied in by `Tools/motion-pull.sh`. The file name says how many flicks are in it: a part like
/// `1flick` or `3flicks` gives the count (`ready-1flick-*.csv`: a minute of holding the phone ready
/// with one deliberate flick), otherwise `flicks-*.csv` holds 5 and `everyday-*.csv` none. With no
/// recordings present, these tests have nothing to check.
@Suite("Recorded motion traces")
struct RecordedFlickTests {
    static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/motion")

    static func traces(prefix: String) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "csv" && $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { $0.path < $1.path }
    }

    static func count(_ url: URL) throws -> Int {
        Trace.run(MotionTrace.parse(try String(contentsOf: url, encoding: .utf8))).count
    }

    /// The number of flicks a recording holds, from its name; nil for a file that doesn't say.
    static func expectedFlicks(in name: String) -> Int? {
        for part in name.split(separator: "-") {
            for suffix in ["flicks", "flick"] where part.hasSuffix(suffix) {
                if let count = Int(part.dropLast(suffix.count)) { return count }
            }
        }
        if name.hasPrefix("flicks") { return 5 }
        if name.hasPrefix("everyday") { return 0 }
        return nil
    }

    @Test func fileNamesGiveTheExpectedCount() {
        #expect(Self.expectedFlicks(in: "ready-1flick-2026-11-23T050925.csv") == 1)
        #expect(Self.expectedFlicks(in: "walk-3flicks-x.csv") == 3)
        #expect(Self.expectedFlicks(in: "flicks-2026-11-22T071006.csv") == 5)
        #expect(Self.expectedFlicks(in: "everyday-2026-11-22T071103.csv") == 0)
        #expect(Self.expectedFlicks(in: "notes.csv") == nil)
    }

    /// Every recording yields exactly the flicks it holds: none missed, none invented.
    @Test func everyRecordingHasExactlyItsFlicks() throws {
        for url in Self.traces(prefix: "") {
            let name = url.lastPathComponent
            guard let expected = Self.expectedFlicks(in: name) else { continue }
            let found = try Self.count(url)
            #expect(found == expected, "\(name): detected \(found), recorded \(expected)")
        }
    }

    @Test func everyRecordedFlickIsDetected() throws {
        for url in Self.traces(prefix: "flicks") {
            let found = try Self.count(url)
            #expect(found == 5, "\(url.lastPathComponent): detected \(found) of 5 flicks")
        }
    }

    @Test func aRecordedWindUpDoesNotRaiseTheAim() throws {
        // The first flick in this recording: held at about +2 degrees of pitch, cocked back to
        // +49 over half a second, then flicked. Reading the aim at the start of the roll gave +48,
        // which lands on the Mac's top edge. Skipped when the recording isn't present.
        guard let url = Self.traces(prefix: "flicks-2026-11-22T071027").first else { return }
        let flicks = Trace.run(MotionTrace.parse(try String(contentsOf: url, encoding: .utf8)))
        let pitch = try #require(flicks.first?.aim?.pitch)
        #expect(abs(pitch) < 0.1, "aim pitch \(pitch) rad: the wind-up leaked into the aim")
    }

    @Test func everydayMovementNeverTriggers() throws {
        for url in Self.traces(prefix: "everyday") {
            let found = try Self.count(url)
            #expect(found == 0, "\(url.lastPathComponent): \(found) false flicks")
        }
    }
}
