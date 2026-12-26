#if DEBUG
import FlickCore
import SwiftUI

/// Debug builds only: records motion traces for tuning the wrist-flick detector.
///
/// Each recording is 15 seconds (60 for the hands-free check) of 100 Hz samples, saved as CSV in
/// Documents/MotionLab. The tests expect 5 flicks in `flicks-*`, none in `everyday-*`, and the
/// count in a name like `ready-1flick-*`. The Mac
/// copies them off with:
/// `xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer
///  --domain-identifier <bundle prefix>.ios --source Documents/MotionLab --destination build/motion`
struct MotionLabView: View {
    enum Kind: String {
        case flicks = "flicks"
        case everyday = "everyday"
        /// The hands-free window (D33): a minute of holding the phone ready, with one deliberate
        /// flick near the end. The name tells the tests to expect exactly one.
        case armed = "ready-1flick"

        var instruction: String {
            switch self {
            case .flicks: "Point at the Mac and flick your wrist 5 times, about 2 seconds apart."
            case .everyday: "Don't flick. Walk a few steps, pick the phone up, put it down, wave it around."
            case .armed: "Hold the phone as if about to send: look at it, tilt to aim, walk a few steps, set it down, pick it up, pocket it and take it out. Near the end, flick once toward the Mac, only once."
            }
        }

        var duration: Int { self == .armed ? 60 : 15 }
    }

    @State private var aimer = MotionAimer()
    @State private var recording: Kind?
    @State private var lines: [String] = []
    @State private var detector = FlickGestureDetector()
    @State private var detected = 0
    @State private var peakRotation = 0.0
    @State private var peakAcceleration = 0.0
    @State private var secondsLeft = 0
    @State private var saved: [String] = []
    @State private var message: String?


    var body: some View {
        List {
            Section {
                Text("Records the sensors while you move the phone, so the flick detector can be tuned on real data. Nothing leaves the phone; the Mac copies the files over the cable.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let recording {
                Section("Recording \(recording.rawValue)") {
                    Text(recording.instruction)
                    LabeledContent("Seconds left", value: "\(secondsLeft)")
                    LabeledContent("Flicks detected", value: "\(detected)")
                    LabeledContent("Peak roll", value: String(format: "%.1f rad/s", peakRotation))
                    LabeledContent("Peak jolt", value: String(format: "%.2f g", peakAcceleration))
                }
            } else {
                Section {
                    Button("Record 5 flicks") { start(.flicks) }
                    Button("Record everyday movement") { start(.everyday) }
                    Button("Record 60 s ready, one flick") { start(.armed) }
                } footer: {
                    Text(aimer.isAvailable ? "Hold the phone the way you would to flick." : "This device has no motion sensors.")
                }
                .disabled(!aimer.isAvailable)
            }
            if let message {
                Section { Text(verbatim: message).font(.footnote) }
            }
            if !saved.isEmpty {
                Section("Saved") {
                    ForEach(saved, id: \.self) { Text(verbatim: $0).font(.caption.monospaced()) }
                }
            }
        }
        .navigationTitle("Motion Lab")
        .onDisappear { aimer.stop() }
    }

    private func start(_ kind: Kind) {
        recording = kind
        lines = [MotionTrace.header]
        detector.reset()
        detected = 0
        peakRotation = 0
        peakAcceleration = 0
        secondsLeft = kind.duration
        message = nil
        aimer.onReading = { reading in record(reading) }
        aimer.start()
        Haptics.impact(.light)
        Task {
            for _ in 0..<kind.duration {
                try? await Task.sleep(for: .seconds(1))
                secondsLeft -= 1
            }
            finish(kind)
        }
    }

    private func record(_ reading: MotionReading) {
        guard recording != nil else { return }
        lines.append(MotionTrace.line(reading))
        peakRotation = max(peakRotation, abs(reading.rotationX))
        let jolt = (reading.accelerationX * reading.accelerationX + reading.accelerationY * reading.accelerationY
            + reading.accelerationZ * reading.accelerationZ).squareRoot()
        peakAcceleration = max(peakAcceleration, jolt)
        if detector.add(reading) != nil {
            detected += 1
            Haptics.impact(.medium)
        }
    }

    private func finish(_ kind: Kind) {
        aimer.stop()
        recording = nil
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let name = "\(kind.rawValue)-\(stamp).csv"
        do {
            let folder = URL.documentsDirectory.appending(path: "MotionLab", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try lines.joined(separator: "\n").write(to: folder.appending(path: name), atomically: true, encoding: .utf8)
            saved.insert(name, at: 0)
            message = "Saved \(lines.count - 1) samples. Detector counted \(detected) flick\(detected == 1 ? "" : "s")."
            Haptics.notify(.success)
        } catch {
            message = "Couldn't save: \(error.localizedDescription)"
            Haptics.notify(.error)
        }
    }
}
#endif
