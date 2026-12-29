// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "SyncCore",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [.library(name: "SyncCore", targets: ["SyncCore"])],
  dependencies: [.package(path: "../CaptureCore")],
  targets: [
    .target(name: "SyncCore", dependencies: ["CaptureCore"]),
    .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"]),
  ],
  swiftLanguageModes: [.v6]
)
