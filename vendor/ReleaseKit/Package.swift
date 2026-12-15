// swift-tools-version: 6.0
import Foundation
import PackageDescription

// An app vendors this file and Sources/ alone (bin/vendor). MEASURED (Swift
// 6.4.4): a test target without its folder fails the whole package's build.
let specs: [Target] = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Tests/ReleaseUpdateTests")
    ? [.testTarget(name: "ReleaseUpdateTests", dependencies: ["ReleaseUpdate"])]
    : []

let package = Package(
    name: "ReleaseKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ReleaseUpdate", targets: ["ReleaseUpdate"]),
        .executable(name: "releasekit-update", targets: ["releasekit-update"]),
    ],
    targets: [
        .target(name: "ReleaseUpdate"),
        .executableTarget(name: "releasekit-update", dependencies: ["ReleaseUpdate"]),
    ] + specs,
    swiftLanguageModes: [.v5]
)
