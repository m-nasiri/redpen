// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Redpen",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "Redpen", path: "Sources/Redpen")]
)
