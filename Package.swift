// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Sweeper", defaultLocalization: "zh-Hans", platforms: [.macOS(.v26)],
    targets: [.executableTarget(name: "Sweeper", path: "Sources")],
    swiftLanguageModes: [.v5]
)
