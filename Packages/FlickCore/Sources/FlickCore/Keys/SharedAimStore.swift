import Foundation

/// Aiming settings the iPhone app and its Share Extension both use (D31).
public struct AimPreferences: Codable, Sendable, Equatable {
    public var calibration: AimCalibration?
    /// Multiplies the default tilt gains, 0.5...2.
    public var sensitivity: Double
    /// Hold the card and flick the wrist to send.
    public var motionFlick: Bool

    public init(calibration: AimCalibration?, sensitivity: Double, motionFlick: Bool) {
        self.calibration = calibration
        self.sensitivity = sensitivity
        self.motionFlick = motionFlick
    }

    /// Out-of-range or non-finite values replaced, whatever was stored.
    var sanitized: AimPreferences {
        let reference = calibration?.reference
        let validCalibration = reference.map { $0.yaw.isFinite && $0.pitch.isFinite && abs($0.yaw) <= 10 && abs($0.pitch) <= 10 } ?? false
        let validSensitivity = sensitivity.isFinite ? min(max(sensitivity, 0.5), 2) : 1
        return AimPreferences(calibration: validCalibration ? calibration : nil, sensitivity: validSensitivity, motionFlick: motionFlick)
    }
}

/// Keeps `AimPreferences` as one small item in the keychain group the app and the extension
/// share (App Groups aren't available on the free team, D9), so calibrating in the app also aims
/// from the share sheet. Without that group each side keeps its own copy, as before.
public struct SharedAimStore: Sendable {
    private let item: any SecretItem
    static let maxBytes = 4096

    public init(service: String, accessGroup: String?) {
        item = KeychainItem(service: service, account: "aim-preferences", accessGroup: accessGroup)
    }

    init(item: any SecretItem) {
        self.item = item
    }

    /// The stored settings, or nil when there are none or they can't be read.
    public func load() -> AimPreferences? {
        guard let data = try? item.read(), data.count <= Self.maxBytes,
              let preferences = try? JSONDecoder().decode(AimPreferences.self, from: data) else { return nil }
        return preferences.sanitized
    }

    /// Best effort: a keychain failure leaves the previous value (the caller keeps its own copy).
    public func save(_ preferences: AimPreferences) {
        guard let data = try? JSONEncoder().encode(preferences.sanitized) else { return }
        try? item.write(data)
    }
}
