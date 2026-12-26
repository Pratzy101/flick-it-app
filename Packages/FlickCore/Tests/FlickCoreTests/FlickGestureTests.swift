import Foundation
import Testing
@testable import FlickCore

/// Synthetic motion traces at 100 Hz. Real recorded traces from the iPhone get added as fixtures
/// once the Motion Lab has captured them.
enum Trace {
    static let rate = 100.0

    /// A bell-shaped pulse: value at `t` for a pulse peaking at `centre` with the given width (s).
    static func bell(_ t: Double, centre: Double, width: Double, peak: Double) -> Double {
        let z = (t - centre) / width
        return peak * exp(-z * z)
    }

    /// `seconds` of samples. `build` returns (rx, ry, rz, ax, ay, az, attitude) for a time.
    static func make(seconds: Double, start: Double = 10,
                     _ build: (Double) -> (Double, Double, Double, Double, Double, Double, Attitude)) -> [MotionReading] {
        (0..<Int(seconds * rate)).map { i in
            let t = Double(i) / rate
            let (rx, ry, rz, ax, ay, az, attitude) = build(t)
            return MotionReading(time: start + t, rotationX: rx, rotationY: ry, rotationZ: rz,
                                 accelerationX: ax, accelerationY: ay, accelerationZ: az, attitude: attitude)
        }
    }

    /// How far a bell-shaped rotation pulse has turned the phone by `t` (its running integral).
    static func turned(_ t: Double, centre: Double, width: Double, peak: Double) -> Double {
        peak * width * Double.pi.squareRoot() / 2 * (1 + erf((t - centre) / width))
    }

    /// A wrist flick peaking at `at`: the top edge snaps forward (negative x roll) with a jolt.
    /// The phone points at `aim`; with `windUp` (radians) it first cocks back, top edge toward you,
    /// which raises the aim, and turns straight into the flick at the top, like a real throw.
    /// Pitch follows the x roll, so the flick swings the aim down.
    static func flick(at peakTime: Double, peak: Double = -15, jolt: Double = 6, windUp: Double = 0,
                      aim: Attitude) -> (Double) -> (Double, Double, Double, Double, Double, Double, Attitude) {
        let windUpCentre = peakTime - 0.22, windUpWidth = 0.08
        let windUpPeak = windUp / (windUpWidth * Double.pi.squareRoot())
        return { t in
            let rx = bell(t, centre: peakTime, width: 0.05, peak: peak)
                + bell(t, centre: windUpCentre, width: windUpWidth, peak: windUpPeak)
            let az = bell(t, centre: peakTime + 0.02, width: 0.04, peak: -jolt)
            let pitch = aim.pitch
                + turned(t, centre: peakTime, width: 0.05, peak: peak)
                + turned(t, centre: windUpCentre, width: windUpWidth, peak: windUpPeak)
            return (rx, 0.4, 0.3, 0.1, 0.2, az, Attitude(yaw: aim.yaw, pitch: pitch))
        }
    }

    static func run(_ readings: [MotionReading], config: FlickGestureDetector.Configuration = .init()) -> [FlickGestureDetector.Flick] {
        var detector = FlickGestureDetector(configuration: config)
        return readings.compactMap { detector.add($0) }
    }
}

@Suite("Flick gesture detector")
struct FlickGestureTests {
    let aim = Attitude(yaw: 0.25, pitch: 0.3)

    @Test func aWristFlickIsRecognisedWithThePreFlickAim() throws {
        let flicks = Trace.run(Trace.make(seconds: 2, Trace.flick(at: 1.0, aim: aim)))
        let flick = try #require(flicks.first)
        let found = try #require(flick.aim)
        #expect(flicks.count == 1)
        // The aim is where the phone pointed before the flick swung it down by about 1.3 rad.
        #expect(abs(found.pitch - aim.pitch) < 0.02)
        #expect(found.yaw == aim.yaw)
        #expect(flick.direction == -1)
        #expect(flick.strength > 0 && flick.strength <= 1)
    }

    @Test func aWindUpBeforeTheFlickDoesNotRaiseTheAim() throws {
        // Held at the aim, then the wrist cocks back 0.6 rad (at about 4 rad/s, under the calm
        // limit) and turns straight into the flick. The roll starts at the top of the wind-up,
        // so reading the aim there would put it 0.57 rad too high: the top edge of the Mac.
        let flicks = Trace.run(Trace.make(seconds: 2, Trace.flick(at: 1.0, windUp: 0.6, aim: aim)))
        let flick = try #require(flicks.first)
        let found = try #require(flick.aim)
        #expect(flicks.count == 1)
        #expect(abs(found.pitch - aim.pitch) < 0.05, "aim pitch \(found.pitch), held at \(aim.pitch)")
    }

    @Test func withoutAStillMomentTheAimComesFromJustBeforeTheRoll() throws {
        // Turning steadily at 1.2 rad/s right up to the flick: there is no still moment to use.
        let turning = Trace.make(seconds: 2) { t in
            let base = Trace.flick(at: 1.0, aim: Attitude(yaw: 0.6 - 1.2 * t, pitch: 0.3))(t)
            return (base.0, 0.4, 1.2, base.3, base.4, base.5, base.6)
        }
        let flick = try #require(Trace.run(turning).first)
        let found = try #require(flick.aim)
        // About 0.075 s before the peak the roll starts; the aim is read 0.05 s before that.
        #expect(abs(found.yaw - (0.6 - 1.2 * 0.875)) < 0.03, "aim yaw \(found.yaw)")
    }

    @Test func aBackwardSnapDoesNotCount() {
        // The top edge snapping toward you is the recoil, not a throw toward the Mac.
        #expect(Trace.run(Trace.make(seconds: 2, Trace.flick(at: 1.0, peak: 15, aim: aim))).isEmpty)
    }

    @Test func eitherDirectionCanBeAllowed() {
        var config = FlickGestureDetector.Configuration()
        config.requiredDirection = 0
        #expect(Trace.run(Trace.make(seconds: 2, Trace.flick(at: 1.0, peak: 15, aim: aim)), config: config).count == 1)
    }

    @Test func wavingThePhoneAroundIsNotAFlick() {
        // Strong snaps back and forth every 0.6 s, each with a jolt: no single one starts from calm.
        let waving = Trace.make(seconds: 4) { t in
            let rx = 14 * sin(2 * .pi * t / 1.2)
            let az = 5 * sin(2 * .pi * t / 0.6)
            return (rx, 1, 1, 0.5, 0.5, az, Attitude(yaw: 0, pitch: 0))
        }
        #expect(Trace.run(waving).isEmpty)
    }

    @Test func aSlowTiltIsNotAFlick() {
        let slow = Trace.make(seconds: 2) { t in
            (Trace.bell(t, centre: 1, width: 0.3, peak: -2.5), 0, 0, 0.05, 0.05, 0.05, Attitude(yaw: 0, pitch: 0.3 - 0.3 * t))
        }
        #expect(Trace.run(slow).isEmpty)
    }

    @Test func aRollWithoutAJoltIsNotAFlick() {
        let noJolt = Trace.make(seconds: 2, Trace.flick(at: 1.0, jolt: 2.5, aim: aim))
        #expect(Trace.run(noJolt).isEmpty)
    }

    @Test func aSideToSideShakeIsNotAFlick() {
        // Strong rotation, but around z (shaking the phone left and right), with jolts.
        let shake = Trace.make(seconds: 2) { t in
            let rz = 9 * sin(2 * .pi * 4 * t)
            return (2.5 * sin(2 * .pi * 4 * t), 1, rz, 1.2 * sin(2 * .pi * 8 * t), 0.3, 0.3, Attitude(yaw: 0, pitch: 0))
        }
        #expect(Trace.run(shake).isEmpty)
    }

    @Test func walkingIsNotAFlick() {
        let walking = Trace.make(seconds: 6) { t in
            (1.2 * sin(2 * .pi * 1.8 * t), 0.8 * sin(2 * .pi * 0.9 * t), 0.5,
             0.1, 0.45 * sin(2 * .pi * 1.8 * t), 0.35 * cos(2 * .pi * 1.8 * t), Attitude(yaw: 0, pitch: 0.4))
        }
        #expect(Trace.run(walking).isEmpty)
    }

    @Test func twoFlicksTooCloseCountOnce() {
        let double = Trace.make(seconds: 2) { t in
            let a = Trace.flick(at: 0.5, aim: Attitude(yaw: 0, pitch: 0))(t)
            let b = Trace.flick(at: 0.9, aim: Attitude(yaw: 0, pitch: 0))(t)
            return (a.0 + b.0, 0.4, 0.3, 0.1, 0.2, a.5 + b.5, a.6)
        }
        #expect(Trace.run(double).count == 1)
    }

    @Test func twoFlicksWellApartCountTwice() {
        let pair = Trace.make(seconds: 4) { t in
            let a = Trace.flick(at: 0.7, aim: Attitude(yaw: 0, pitch: 0))(t)
            let b = Trace.flick(at: 2.6, aim: Attitude(yaw: 0, pitch: 0))(t)
            return (a.0 + b.0, 0.4, 0.3, 0.1, 0.2, a.5 + b.5, a.6)
        }
        #expect(Trace.run(pair).count == 2)
    }

    @Test func badSamplesAreIgnored() {
        var detector = FlickGestureDetector()
        let nan = MotionReading(time: 1, rotationX: .nan, rotationY: 0, rotationZ: 0,
                                accelerationX: 0, accelerationY: 0, accelerationZ: 0, attitude: aim)
        #expect(detector.add(nan) == nil)
    }

    @Test func tracesRoundTripThroughCSV() {
        let readings = Trace.make(seconds: 0.2, Trace.flick(at: 0.1, aim: aim))
        let csv = ([MotionTrace.header] + readings.map(MotionTrace.line)).joined(separator: "\n")
        let parsed = MotionTrace.parse(csv)
        #expect(parsed.count == readings.count)
        #expect(abs(parsed[5].rotationX - readings[5].rotationX) < 1e-4)
    }
}
