// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MirrorCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "MirrorCore", targets: ["MirrorCore"])],
    targets: [
        .target(name: "MirrorCore"),
        .testTarget(name: "MirrorCoreTests", dependencies: ["MirrorCore"]),
    ]
)
