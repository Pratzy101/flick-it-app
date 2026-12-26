import Foundation

/// One motion sample, in the device's own axes: x to the right, y toward the top edge, z out of
/// the screen. Taken from `CMDeviceMotion` at about 100 Hz.
public struct MotionReading: Sendable, Equatable, Codable {
    /// Seconds, monotonic (`CMDeviceMotion.timestamp`).
    public var time: TimeInterval
    /// Rotation speed around x, y and z in radians per second.
    public var rotationX: Double
    public var rotationY: Double
    public var rotationZ: Double
    /// Acceleration without gravity, in g.
    public var accelerationX: Double
    public var accelerationY: Double
    public var accelerationZ: Double
    /// Where the phone points (the aim), as `AimSolver` expects it.
    public var attitude: Attitude

    public init(time: TimeInterval, rotationX: Double, rotationY: Double, rotationZ: Double,
                accelerationX: Double, accelerationY: Double, accelerationZ: Double, attitude: Attitude) {
        self.time = time
        self.rotationX = rotationX
        self.rotationY = rotationY
        self.rotationZ = rotationZ
        self.accelerationX = accelerationX
        self.accelerationY = accelerationY
        self.accelerationZ = accelerationZ
        self.attitude = attitude
    }

    var accelerationMagnitude: Double {
        (accelerationX * accelerationX + accelerationY * accelerationY + accelerationZ * accelerationZ).squareRoot()
    }

    var rotationMagnitude: Double {
        (rotationX * rotationX + rotationY * rotationY + rotationZ * rotationZ).squareRoot()
    }
}

/// Recognises a wrist flick toward the Mac from motion samples. Pure and deterministic, so it can
/// be tested against recorded traces.
///
/// A flick is a short, sharp roll around the phone's x axis (the top edge snapping toward or away
/// from you) that clearly dominates the other two axes, together with a brief jolt of acceleration,
/// all within a fraction of a second. Walking, setting the phone down or shaking it side to side
/// doesn't produce that combination. The aim is taken from the last steady moment before the
/// throw, because the flick itself swings the phone off target and so can a wind-up before it.
///
/// The caller feeds samples only while the flick is armed (thumb on the card).
public struct FlickGestureDetector: Sendable {
    /// Defaults tuned on the owner's recorded traces (22 Nov 2026, iPhone 14 Plus): 15 real flicks
    /// peaked at 13.0–18.8 rad/s, always forward, with 4.9–9.1 g jolts and ≥ 3.7× axis dominance;
    /// waving the phone around reached similar speeds but in both directions, with weaker jolts,
    /// less dominance, or other strong snaps just before. See Docs/DECISIONS.md D26.
    public struct Configuration: Sendable, Equatable, Codable {
        /// Peak rotation speed around x needed for a flick, rad/s.
        public var minPeakRotation: Double = 10.0
        /// -1: only the top edge snapping away from you (toward the Mac) counts; +1 the opposite;
        /// 0 either. The recoil after a real flick goes the other way, so this also stops doubles.
        public var requiredDirection: Int = -1
        /// Rotation speed around x at which a flick is considered to have started, rad/s.
        public var onsetRotation: Double = 1.5
        /// The x rotation must exceed the other axes by this factor at the peak.
        public var axisDominance: Double = 3.0
        /// Peak acceleration (gravity removed) needed near the rotation peak, g.
        public var minPeakAcceleration: Double = 4.0
        /// A flick starts from calm: no x rotation this fast in the lookback before it began.
        public var quietRotation: Double = 6.0
        public var quietLookback: TimeInterval = 0.8
        /// The jolt must happen within this long of the rotation peak, s.
        public var coincidenceWindow: TimeInterval = 0.15
        /// The aim is where the phone last held still before the throw: total rotation speed below
        /// this (rad/s) for at least `steadyDuration`, found within `windUpLookback` before the
        /// roll began. Cocking the wrist back first tilts the phone up by tens of degrees, and the
        /// roll only starts at the top of that, so the start of the roll is the wrong place to read
        /// it (one recorded wind-up added 45 degrees and landed items on the top edge).
        public var steadyRotation: Double = 1.0
        public var steadyDuration: TimeInterval = 0.08
        public var windUpLookback: TimeInterval = 0.8
        /// Without a steady moment (the phone was already moving), the aim is read this long
        /// before the roll began, s.
        public var aimLead: TimeInterval = 0.05
        /// After a flick, nothing else counts for this long, s.
        public var cooldown: TimeInterval = 1.0
        /// Rotation speed treated as the strongest flick when scaling `strength`, rad/s.
        public var strongRotation: Double = 20.0

        public init() {}
    }

    /// A recognised flick.
    public struct Flick: Sendable, Equatable {
        /// Time of the rotation peak.
        public let time: TimeInterval
        /// Where the phone pointed when it last held still before the flick (or, if it never did,
        /// just before the roll), or nil if no earlier sample was kept.
        public let aim: Attitude?
        /// 0...1, from how fast the wrist turned. Drives the fly-in speed on the Mac.
        public let strength: Double
        /// +1 when the top edge rolled toward the screen side, -1 the other way. Kept for tuning.
        public let direction: Int
    }

    public var configuration: Configuration

    private var history: [MotionReading] = []
    private struct Candidate {
        var peak: MotionReading
        let onset: TimeInterval
        /// The roll has dropped below half its peak; the peak is final.
        var fallen = false
    }

    private enum Verdict {
        case accepted(Flick)
        case rejected
        /// Everything matches except the jolt, which may still be arriving.
        case needsJolt
    }

    private var candidate: Candidate?
    private var cooldownUntil: TimeInterval = -.infinity
    /// Longer than `quietLookback` plus the evaluation delay, so the calm-before check sees the
    /// whole lookback (at 0.8 s it lost the snap just before a waving motion).
    private static let historyLength: TimeInterval = 1.5

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Forgets everything (call when the flick is armed again).
    public mutating func reset() {
        history.removeAll()
        candidate = nil
        cooldownUntil = -.infinity
    }

    /// Feeds one sample (in time order). Returns a flick when one completes.
    public mutating func add(_ reading: MotionReading) -> Flick? {
        guard reading.time.isFinite, reading.rotationX.isFinite, reading.rotationY.isFinite,
              reading.rotationZ.isFinite, reading.accelerationMagnitude.isFinite else { return nil }
        if let last = history.last, reading.time < last.time { reset() } // clock went backwards
        history.append(reading)
        history.removeAll { reading.time - $0.time > Self.historyLength }

        guard reading.time >= cooldownUntil else {
            candidate = nil
            return nil
        }

        let rotation = abs(reading.rotationX)
        if var current = candidate {
            if !current.fallen, rotation > abs(current.peak.rotationX) {
                current.peak = reading
                candidate = current
                return nil
            }
            // The roll has peaked once it falls to half, or a short while has passed.
            if rotation < abs(current.peak.rotationX) * 0.5 { current.fallen = true }
            let timedOut = reading.time - current.peak.time > configuration.coincidenceWindow
            guard current.fallen || timedOut else {
                candidate = current
                return nil
            }
            // The jolt often peaks a few hundredths of a second after the roll, so keep looking
            // for it until the window closes (deciding at the fall missed a real flick).
            switch evaluate(peak: current.peak, onset: current.onset) {
            case .accepted(let flick):
                candidate = nil
                return flick
            case .rejected:
                candidate = nil
            case .needsJolt:
                candidate = timedOut ? nil : current
            }
            return nil
        }

        if rotation >= configuration.minPeakRotation {
            candidate = Candidate(peak: reading, onset: onsetTime(before: reading))
        }
        return nil
    }

    // MARK: Private

    private mutating func evaluate(peak: MotionReading, onset: TimeInterval) -> Verdict {
        let direction = peak.rotationX >= 0 ? 1 : -1
        if configuration.requiredDirection != 0, direction != configuration.requiredDirection { return .rejected }
        // Waving the phone around produces strong snaps in a row; a flick starts from calm.
        let wasBusy = history.contains { sample in
            sample.time >= peak.time - configuration.quietLookback
                && sample.time < onset - configuration.aimLead
                && abs(sample.rotationX) >= configuration.quietRotation
        }
        if wasBusy { return .rejected }
        let x = abs(peak.rotationX)
        let others = max(abs(peak.rotationY), abs(peak.rotationZ))
        guard x >= configuration.axisDominance * others else { return .rejected }

        let window = configuration.coincidenceWindow
        let jolt = history
            .filter { abs($0.time - peak.time) <= window }
            .map(\.accelerationMagnitude)
            .max() ?? 0
        guard jolt >= configuration.minPeakAcceleration else { return .needsJolt }

        let aim = aim(before: onset)
        let span = max(configuration.strongRotation - configuration.minPeakRotation, 0.001)
        let strength = min(1, max(0, (x - configuration.minPeakRotation) / span))
        cooldownUntil = peak.time + configuration.cooldown
        return .accepted(Flick(time: peak.time, aim: aim, strength: strength, direction: direction))
    }

    /// Where the phone pointed before the throw: the end of the latest steady stretch before the
    /// roll began, so a wind-up doesn't count. Falls back to just before the roll when the phone
    /// never held still in the lookback.
    private func aim(before onset: TimeInterval) -> Attitude? {
        let earliest = onset - configuration.windUpLookback
        var steadyEnd: MotionReading?
        for sample in history.reversed() where sample.time <= onset {
            guard sample.time >= earliest else { break }
            guard sample.rotationMagnitude < configuration.steadyRotation else {
                steadyEnd = nil
                continue
            }
            let end = steadyEnd ?? sample
            // A hair of slack so 8 samples 10 ms apart count as 80 ms despite rounding.
            if end.time - sample.time >= configuration.steadyDuration - 1e-6 { return end.attitude }
            steadyEnd = end
        }
        let aimTime = onset - configuration.aimLead
        return history.last { $0.time <= aimTime }?.attitude ?? history.first?.attitude
    }

    /// When the roll leading to this sample began: the last earlier sample below the onset speed.
    private func onsetTime(before reading: MotionReading) -> TimeInterval {
        for sample in history.reversed() where sample.time < reading.time {
            if abs(sample.rotationX) < configuration.onsetRotation { return sample.time }
        }
        return history.first?.time ?? reading.time
    }
}

// MARK: - Recording format

/// CSV for recorded traces, so real flicks can become test fixtures.
public enum MotionTrace {
    public static let header = "time,rx,ry,rz,ax,ay,az,yaw,pitch"

    public static func line(_ r: MotionReading) -> String {
        [r.time, r.rotationX, r.rotationY, r.rotationZ, r.accelerationX, r.accelerationY, r.accelerationZ,
         r.attitude.yaw, r.attitude.pitch].map { String(format: "%.5f", $0) }.joined(separator: ",")
    }

    /// Parses a trace written by `line`. Skips the header and malformed lines.
    public static func parse(_ text: String) -> [MotionReading] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let fields = raw.split(separator: ",").compactMap { Double($0) }
            guard fields.count == 9 else { return nil }
            return MotionReading(
                time: fields[0], rotationX: fields[1], rotationY: fields[2], rotationZ: fields[3],
                accelerationX: fields[4], accelerationY: fields[5], accelerationZ: fields[6],
                attitude: Attitude(yaw: fields[7], pitch: fields[8])
            )
        }
    }
}
