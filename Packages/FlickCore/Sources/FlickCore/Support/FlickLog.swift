import OSLog

/// Diagnostics. Logs connection lifecycle, interface types and wire error codes only:
/// never file names, links, keys or content, and peer addresses only as private values.
enum FlickLog {
    static let network = Logger(subsystem: FlickBundle.logSubsystem, category: "Network")
    /// Per-item timing and the route each send took.
    static let transfer = Logger(subsystem: FlickBundle.logSubsystem, category: "Transfer")
}
