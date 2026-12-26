import Foundation
import Network
import Testing
@testable import FlickCore

@Suite("ConnectionDiagnosis")
struct ConnectionDiagnosisTests {
    @Test(arguments: [
        (true, SendFailure.noAnswer, ConnectionDiagnosis.visibleNoAnswer),
        (false, SendFailure.noAnswer, ConnectionDiagnosis.notVisible),
        (true, SendFailure.refused, ConnectionDiagnosis.refused),
        (false, SendFailure.refused, ConnectionDiagnosis.refused),
        (true, SendFailure.other, ConnectionDiagnosis.other),
        (false, SendFailure.other, ConnectionDiagnosis.other),
    ])
    func diagnoseCoversEveryCombination(inList: Bool, failure: SendFailure, expected: ConnectionDiagnosis) {
        #expect(ConnectionDiagnosis.diagnose(inBrowseList: inList, failure: failure) == expected)
    }

    @Test func errorsMapToFailureKinds() {
        // Before the handshake finished.
        #expect(SendFailure(FlickError.connectionFailed("no answer within 10 s; path satisfied via en0"), reachedTransfer: false) == .noAnswer)
        #expect(SendFailure(FlickError.connectionFailed("ETIMEDOUT – Operation timed out"), reachedTransfer: false) == .noAnswer)
        #expect(SendFailure(FlickError.connectionFailed("DNS error -65554"), reachedTransfer: false) == .noAnswer)
        #expect(SendFailure(FlickError.timedOut, reachedTransfer: false) == .noAnswer)
        #expect(SendFailure(FlickError.connectionClosed, reachedTransfer: false) == .noAnswer)
        #expect(SendFailure(FlickError.connectionFailed("ECONNREFUSED – Connection refused"), reachedTransfer: false) == .refused)
        #expect(SendFailure(FlickError.notPaired, reachedTransfer: false) == .refused)
        #expect(SendFailure(FlickError.pairingRejected, reachedTransfer: false) == .refused)
        // A drop after the item was on its way is not a reachability problem.
        #expect(SendFailure(FlickError.connectionFailed("Broken pipe"), reachedTransfer: true) == .other)
        #expect(SendFailure(FlickError.timedOut, reachedTransfer: true) == .other)
        #expect(SendFailure(FlickError.connectionClosed, reachedTransfer: true) == .other)
        #expect(SendFailure(FlickError.notPaired, reachedTransfer: true) == .refused)
    }

    @Test(arguments: [
        FlickError.badOffer("x"), .hashMismatch, .cancelled, .declined, .tooLarge(limit: 1), .unsupportedLink,
        .peerMismatch, .protocolViolation("x"), .fileError("x"), .keyStore("x"), .verificationFailed,
        .remote(code: "busy", message: "x"),
    ])
    func otherErrorsGetNoDoctor(error: FlickError) {
        #expect(SendFailure(error, reachedTransfer: false) == .other)
        #expect(SendFailure(error, reachedTransfer: true) == .other)
    }

    @Test func foreignErrorsAreOther() {
        struct Foreign: Error {}
        #expect(SendFailure(Foreign(), reachedTransfer: false) == .other)
        #expect(SendFailure(CancellationError(), reachedTransfer: false) == .other)
    }

    @Test func transportRefusalTextMatchesTheMarker() {
        // The classifier reads this text; if the transport's wording changes, this fails first.
        let refused = NetworkRecordChannel.describe(.posix(.ECONNREFUSED))
        #expect(refused.contains(SendFailure.refusedMarker))
        let timedOut = NetworkRecordChannel.describe(.posix(.ETIMEDOUT))
        #expect(!timedOut.contains(SendFailure.refusedMarker))
        #expect(SendFailure(FlickError.connectionFailed(refused), reachedTransfer: false) == .refused)
    }

    @Test func otherHasNoAdvice() {
        for os in [ReceiverOS.windows, .mac, .unknown] {
            #expect(ConnectionDiagnosis.other.advice(for: os) == nil)
        }
    }

    @Test(arguments: [ConnectionDiagnosis.notVisible, .visibleNoAnswer])
    func adviceNamesTheComputersOwnFix(diagnosis: ConnectionDiagnosis) throws {
        let windows = try #require(diagnosis.advice(for: .windows)).steps.joined(separator: "\n")
        let mac = try #require(diagnosis.advice(for: .mac)).steps.joined(separator: "\n")
        #expect(windows.contains("Windows Firewall"))
        #expect(!windows.contains("macOS") && !windows.contains("System Settings > Privacy"))
        #expect(mac.contains("System Settings"))
        #expect(!mac.contains("Windows Firewall") && !mac.contains("tray"))
    }

    @Test(arguments: [ConnectionDiagnosis.notVisible, .visibleNoAnswer])
    func unknownOSShowsBothFixes(diagnosis: ConnectionDiagnosis) throws {
        let steps = try #require(diagnosis.advice(for: .unknown)).steps
        #expect(steps.contains { $0.hasPrefix("Windows: ") })
        #expect(steps.contains { $0.hasPrefix("Mac: ") })
    }

    @Test func firewallAdviceNamesTheRealPort() throws {
        let text = try #require(ConnectionDiagnosis.visibleNoAnswer.advice(for: .windows)).steps.joined()
        #expect(text.contains("8765"))
    }

    @Test func refusedAdviceIsTheSameOnEveryOS() throws {
        let windows = try #require(ConnectionDiagnosis.refused.advice(for: .windows))
        #expect(windows == ConnectionDiagnosis.refused.advice(for: .mac))
        #expect(windows == ConnectionDiagnosis.refused.advice(for: .unknown))
        #expect(windows.steps.joined().contains("Pair again"))
    }

    @Test(arguments: [ConnectionDiagnosis.notVisible, .visibleNoAnswer, .refused])
    func everyCardHasAHeadlineAndSteps(diagnosis: ConnectionDiagnosis) throws {
        for os in [ReceiverOS.windows, .mac, .unknown] {
            let advice = try #require(diagnosis.advice(for: os))
            #expect(!advice.headline.isEmpty)
            #expect(!advice.steps.isEmpty)
            #expect(advice.steps.allSatisfy { !$0.isEmpty })
        }
    }
}

@Suite("ReceiverOS")
struct ReceiverOSTests {
    @Test func acceptsOnlyTheExactValues() {
        #expect(ReceiverOS(txtValue: "windows") == .windows)
        #expect(ReceiverOS(txtValue: "mac") == .mac)
    }

    @Test(arguments: [
        nil, "", " ", "Windows", "WINDOWS", "Mac", "MAC", " windows", "windows ", "windows\n", "windows\0", "win", "macos", "mac os",
        "linux", "android", "unknown", "windows,mac", "windows;mac", "\u{FF57}indows", "wind\u{200B}ows", "../../etc/passwd",
        "<script>", "%00", String(repeating: "windows", count: 1_000), String(repeating: "\u{202E}", count: 100),
    ] as [String?])
    func everythingElseIsUnknown(value: String?) {
        #expect(ReceiverOS(txtValue: value) == .unknown)
    }

    @Test func hostileValuesStillGiveUsableAdvice() throws {
        let os = ReceiverOS(txtValue: "windows\0<script>")
        let advice = try #require(ConnectionDiagnosis.notVisible.advice(for: os))
        #expect(advice.steps.contains { $0.hasPrefix("Windows: ") } && advice.steps.contains { $0.hasPrefix("Mac: ") })
        #expect(!advice.steps.joined().contains("<script>"))
    }

    @Test func discoveredMacKeepsTheOSAcrossSightings() {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        let bare = DiscoveredMac(name: "PC", fingerprint: nil, endpoint: endpoint)
        let tagged = DiscoveredMac(name: "PC", fingerprint: nil, endpoint: endpoint, os: .windows)
        #expect(bare.os == .unknown)
        #expect(bare.merged(with: tagged).os == .windows)
        #expect(tagged.merged(with: bare).os == .windows)
    }
}
