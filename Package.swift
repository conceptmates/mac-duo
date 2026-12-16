// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Beam",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BeamCore"),
        .target(name: "CVirtualDisplay", linkerSettings: [.linkedFramework("CoreGraphics")]),
        .executableTarget(name: "BeamHost", dependencies: ["BeamCore", "CVirtualDisplay"]),
        .executableTarget(name: "BeamView", dependencies: ["BeamCore"]),
        .executableTarget(name: "BeamProbe", dependencies: ["BeamCore"]),
    ]
)
