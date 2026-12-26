import Foundation

/// Device attitude in radians, as reported by Core Motion (`CMAttitude.yaw` / `.pitch`).
public struct Attitude: Sendable, Equatable, Codable {
    public var yaw: Double
    public var pitch: Double

    public init(yaw: Double, pitch: Double) {
        self.yaw = yaw
        self.pitch = pitch
    }
}

/// The attitude captured while the user points the phone at the centre of the Mac screen.
public struct AimCalibration: Sendable, Equatable, Codable {
    public var reference: Attitude

    public init(reference: Attitude) {
        self.reference = reference
    }
}

/// Everything the solver needs for one flick.
public struct AimInput: Sendable, Equatable {
    /// Current attitude, or nil when there is no motion data (Simulator, permission denied).
    public var attitude: Attitude?
    /// Calibration reference, or nil when the user hasn't calibrated.
    public var calibration: AimCalibration?
    /// Release velocity of the swipe, in points per second, y pointing down.
    public var swipeVelocity: Vector2
    /// Screen widths moved per radian of yaw.
    public var gainX: Double
    /// Screen heights moved per radian of pitch.
    public var gainY: Double
    /// Weight of the tilt estimate when both estimates exist (0...1).
    public var tiltWeight: Double
    /// Swipe speed (points/s) that maps to the top of the target area.
    public var maxSwipeSpeed: Double

    public init(
        attitude: Attitude? = nil,
        calibration: AimCalibration? = nil,
        swipeVelocity: Vector2,
        gainX: Double = 1.4,
        gainY: Double = 1.6,
        tiltWeight: Double = 0.75,
        maxSwipeSpeed: Double = 4000
    ) {
        self.attitude = attitude
        self.calibration = calibration
        self.swipeVelocity = swipeVelocity
        self.gainX = gainX
        self.gainY = gainY
        self.tiltWeight = tiltWeight
        self.maxSwipeSpeed = maxSwipeSpeed
    }
}

/// Turns tilt and swipe into a landing point. Pure and deterministic.
public enum AimSolver {
    /// Minimum upward release speed, in points per second, for a swipe to count as a flick.
    public static let minimumFlickSpeed: Double = 500
    /// Widest angle from vertical, in radians, that still counts as an upward flick.
    public static let maximumFlickAngle: Double = .pi / 3

    /// The landing point for a flick. Uses the tilt when attitude and calibration both exist,
    /// otherwise the swipe alone.
    public static func solve(_ input: AimInput) -> NormalizedPoint {
        let swipe = swipePoint(velocity: input.swipeVelocity, maxSpeed: input.maxSwipeSpeed)
        guard let attitude = input.attitude, let calibration = input.calibration else {
            return swipe.clamped
        }
        let tilt = tiltPoint(attitude: attitude, calibration: calibration, gainX: input.gainX, gainY: input.gainY)
        let weight = clamp(input.tiltWeight.isFinite ? input.tiltWeight : 0, 0, 1)
        return NormalizedPoint(
            x: weight * tilt.x + (1 - weight) * swipe.x,
            y: weight * tilt.y + (1 - weight) * swipe.y
        ).clamped
    }

    /// Point from tilt alone. Turning left (yaw up) moves left; tilting the top up (pitch up) moves up.
    public static func tiltPoint(attitude: Attitude, calibration: AimCalibration, gainX: Double, gainY: Double) -> NormalizedPoint {
        let deltaYaw = wrap(attitude.yaw - calibration.reference.yaw)
        let deltaPitch = wrap(attitude.pitch - calibration.reference.pitch)
        return NormalizedPoint(x: 0.5 - gainX * deltaYaw, y: 0.5 - gainY * deltaPitch).clamped
    }

    /// Point from the swipe alone. The angle from vertical picks x (45 degrees reaches the edge);
    /// faster flicks land higher.
    public static func swipePoint(velocity: Vector2, maxSpeed: Double) -> NormalizedPoint {
        guard velocity.dx.isFinite, velocity.dy.isFinite, velocity.length > 0 else { return .center }
        let angle = atan2(velocity.dx, -velocity.dy) // 0 = straight up, positive = to the right
        let x = 0.5 + clamp(angle / (.pi / 4), -1, 1) * 0.5
        let span = max(maxSpeed - minimumFlickSpeed, 1)
        let t = clamp((velocity.length - minimumFlickSpeed) / span, 0, 1)
        let y = 0.85 - 0.7 * t
        return NormalizedPoint(x: x, y: y).clamped
    }

    /// True when a release velocity is fast enough and upward enough to send.
    public static func isFlick(velocity: Vector2, minimumSpeed: Double = minimumFlickSpeed) -> Bool {
        guard velocity.dx.isFinite, velocity.dy.isFinite, velocity.dy < 0 else { return false }
        guard -velocity.dy >= minimumSpeed else { return false }
        let angle = abs(atan2(velocity.dx, -velocity.dy))
        return angle <= maximumFlickAngle
    }

    /// Wraps an angle into -pi...pi.
    static func wrap(_ angle: Double) -> Double {
        guard angle.isFinite else { return 0 }
        var a = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi }
        if a < -.pi { a += 2 * .pi }
        return a
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(upper, max(lower, value))
    }
}
