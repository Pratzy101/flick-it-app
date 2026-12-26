import Foundation

/// Naming that comes from the build: the bundle ID prefix each builder sets as
/// `FLICKIT_BUNDLE_PREFIX` (Config/Local.xcconfig), injected into every app's Info.plist as
/// `FlickitBundlePrefix`. Keychain service names derive from it, so a builder's own apps never
/// share keychain items with anyone else's, and an existing install keeps finding its keys.
public enum FlickBundle {
    /// The public default, used when a build doesn't set its own prefix.
    public static let defaultPrefix = "com.example.flickit"

    /// The unified-log subsystem for every Flick-it component.
    public static let logSubsystem = "flickit"

    /// The prefix this app was built with.
    public static func prefix(in bundle: Bundle = .main) -> String {
        guard let value = bundle.object(forInfoDictionaryKey: "FlickitBundlePrefix") as? String,
              !value.isEmpty, !value.hasPrefix("$(") else { return defaultPrefix }
        return value
    }

    /// A keychain service name under this app's prefix, for example "<prefix>.ios.identity".
    public static func service(_ suffix: String, in bundle: Bundle = .main) -> String {
        "\(prefix(in: bundle)).\(suffix)"
    }
}
