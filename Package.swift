// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "Archiver", platforms: [.macOS("26.0")], products: [
    .library(name: "ArchiverCore", targets: ["ArchiverCore"]),
    .executable(name: "Archiver", targets: ["ArchiverApp"]),
    .executable(name: "ArchiverLauncher", targets: ["ArchiverLauncher"])
], targets: [
    .target(name: "ArchiverCore"),
    .executableTarget(name: "ArchiverApp", dependencies: ["ArchiverCore"]),
    .executableTarget(name: "ArchiverLauncher", dependencies: ["ArchiverCore"]),
    .testTarget(name: "ArchiverCoreTests", dependencies: ["ArchiverCore"]),
    .testTarget(name: "ArchiverAppTests", dependencies: ["ArchiverApp", "ArchiverCore"])
])
