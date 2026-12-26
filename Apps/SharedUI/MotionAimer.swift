import CoreMotion
import FlickCore
import Observation
import os

/// Reads device motion at 100 Hz and turns it into the `Attitude` that `AimSolver` expects, plus a
/// raw `MotionReading` per sample for the wrist-flick detector.
///
/// Euler yaw and pitch hit gimbal lock when the phone is held upright, so the aim direction is a
/// pointing vector instead: the bisector of the device's top edge (+y) and its back camera (-z).
/// It points roughly at the Mac however the phone is held, from flat to upright.
///
/// The reference frame's X axis is arbitrary and is chosen again every time updates start, so yaw
/// only means something within one session. The first sample of a session (and `recenter()`)
/// reports `yawAnchor`; later samples report yaw relative to that. Pitch is measured against
/// gravity, so it is absolute and a stored calibration pitch stays valid.
///
/// Shared with the Share Extension: CoreMotion only, nothing app-only.
@MainActor
@Observable
final class MotionAimer {
    /// Latest attitude, or nil when there is no motion data (Simulator, not started, stopped).
    /// Changes 60 times a second; read it only from small views or from event handlers.
    private(set) var currentAttitude: Attitude?

    /// True while samples arrive. Changes only on transitions, so any view can read it cheaply.
    private(set) var isReceivingData = false

    /// Yaw reported for the first sample after `start()` and after `recenter()`.
    /// The flick screen sets it to the calibration's reference yaw, so the aim starts centred.
    @ObservationIgnored var yawAnchor: Double = 0

    /// Called on the main actor for every sample, with rotation, acceleration and the aim.
    @ObservationIgnored var onReading: ((MotionReading) -> Void)?

    @ObservationIgnored private var manager: CMMotionManager?
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var yawOrigin: Double?
    @ObservationIgnored private var lastRawYaw: Double?
    @ObservationIgnored private var checkedAxes = false

    private static let logger = Logger(subsystem: FlickBundle.logSubsystem, category: "Aim")

    init() {}

    /// False on the Simulator and on devices without a gyroscope.
    var isAvailable: Bool {
        motionManager().isDeviceMotionAvailable
    }

    func start() {
        guard !isRunning else { return }
        let manager = motionManager()
        guard manager.isDeviceMotionAvailable else { return }

        let frames = CMMotionManager.availableAttitudeReferenceFrames()
        let frame: CMAttitudeReferenceFrame = frames.contains(.xArbitraryCorrectedZVertical)
            ? .xArbitraryCorrectedZVertical
            : .xArbitraryZVertical

        isRunning = true
        yawOrigin = nil
        lastRawYaw = nil
        // 100 Hz: a wrist flick lasts about a tenth of a second, so 60 Hz would see too few samples.
        manager.deviceMotionUpdateInterval = 1.0 / 100.0
        // The handler is explicitly @Sendable so it never inherits main-actor isolation (which
        // would add a runtime isolation check). It runs on the main queue, so hopping back is safe.
        manager.startDeviceMotionUpdates(using: frame, to: .main) { @Sendable [weak self] motion, _ in
            guard let motion, let sample = MotionSample(motion), let self else { return }
            MainActor.assumeIsolated {
                self.ingest(sample)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        manager?.stopDeviceMotionUpdates()
        isRunning = false
        yawOrigin = nil
        lastRawYaw = nil
        currentAttitude = nil
        onReading = nil
        if isReceivingData { isReceivingData = false }
    }

    /// Makes the direction the phone points now report `yawAnchor`, i.e. the horizontal centre.
    func recenter() {
        guard let lastRawYaw else { return }
        yawOrigin = lastRawYaw - yawAnchor
    }

    // MARK: Private

    private func motionManager() -> CMMotionManager {
        if let manager { return manager }
        let created = CMMotionManager()
        manager = created
        return created
    }

    private func ingest(_ sample: MotionSample) {
        // Updates already queued on the main queue can still arrive after stop().
        guard isRunning else { return }
        if yawOrigin == nil {
            yawOrigin = sample.rawYaw - yawAnchor
        }
        lastRawYaw = sample.rawYaw
        let yaw = Self.wrap(sample.rawYaw - (yawOrigin ?? 0))
        let attitude = Attitude(yaw: yaw, pitch: sample.pitch)
        currentAttitude = attitude
        onReading?(MotionReading(
            time: sample.time,
            rotationX: sample.rotation.x, rotationY: sample.rotation.y, rotationZ: sample.rotation.z,
            accelerationX: sample.acceleration.x, accelerationY: sample.acceleration.y, accelerationZ: sample.acceleration.z,
            attitude: attitude
        ))
        if !isReceivingData { isReceivingData = true }
        #if DEBUG
        checkAxes(sample)
        #endif
    }

    #if DEBUG
    /// Once per aimer: the top edge's elevation from the rotation matrix must match gravity.
    /// A mismatch means rows and columns are transposed and the aim maths is wrong.
    private func checkAxes(_ sample: MotionSample) {
        // Near flat both values are ~0 and prove nothing, so wait for some tilt.
        guard !checkedAxes, abs(sample.gravityY) > 0.3 else { return }
        checkedAxes = true
        let difference = abs(sample.topElevation - sample.gravityElevation)
        if difference > 0.1 {
            Self.logger.warning(
                "Rotation matrix check failed: top-edge elevation \(sample.topElevation, privacy: .public) rad vs gravity \(sample.gravityElevation, privacy: .public) rad. Rows and columns may be transposed."
            )
        } else {
            Self.logger.debug("Rotation matrix rows agree with gravity.")
        }
    }
    #endif

    /// Wraps an angle into -pi...pi.
    private static func wrap(_ angle: Double) -> Double {
        guard angle.isFinite else { return 0 }
        var a = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi }
        if a < -.pi { a += 2 * .pi }
        return a
    }
}

/// The numbers taken from one `CMDeviceMotion`, computed on the handler's thread.
private struct MotionSample: Sendable {
    /// Azimuth of the pointing vector in the session's reference frame. Turning left increases it.
    let rawYaw: Double
    /// Elevation of the pointing vector. Tilting the top up increases it.
    let pitch: Double
    /// Elevation of the device's y axis, from the rotation matrix (debug check).
    let topElevation: Double
    /// The same elevation from gravity (debug check).
    let gravityElevation: Double
    let gravityY: Double
    /// For the flick detector: timestamp, rotation rate (rad/s) and acceleration without gravity (g).
    let time: TimeInterval
    let rotation: SIMD3<Double>
    let acceleration: SIMD3<Double>

    init?(_ motion: CMDeviceMotion) {
        let m = motion.attitude.rotationMatrix
        // The rows are the device axes in reference coordinates (Z up).
        let top = SIMD3<Double>(m.m21, m.m22, m.m23)          // device +y: top edge
        let screenNormal = SIMD3<Double>(m.m31, m.m32, m.m33) // device +z: out of the screen
        // Top edge plus back camera (-z): points at the Mac from flat to upright.
        let d = top - screenNormal
        let length = (d * d).sum().squareRoot()
        guard length.isFinite, length > 1e-6 else { return nil }
        let n = d / length

        rawYaw = atan2(n.y, n.x)
        pitch = asin(Self.clampUnit(n.z))
        topElevation = asin(Self.clampUnit(m.m23))
        gravityElevation = asin(Self.clampUnit(-motion.gravity.y))
        gravityY = motion.gravity.y
        time = motion.timestamp
        rotation = SIMD3(motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z)
        acceleration = SIMD3(motion.userAcceleration.x, motion.userAcceleration.y, motion.userAcceleration.z)
    }

    private static func clampUnit(_ value: Double) -> Double {
        min(1, max(-1, value))
    }
}
