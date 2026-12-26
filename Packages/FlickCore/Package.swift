// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FlickCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "FlickCore", targets: ["FlickCore"]),
    ],
    targets: [
        .target(name: "FlickCore"),
        // The motion recordings are read from disk via #filePath (RecordedFlickTests), not as resources.
        .testTarget(name: "FlickCoreTests", dependencies: ["FlickCore"], exclude: ["Fixtures"]),
    ]
)
