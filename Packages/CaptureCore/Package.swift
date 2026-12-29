// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "CaptureCore",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [.library(name: "CaptureCore", targets: ["CaptureCore"])],
  targets: [
    .target(
      name: "CaptureCore",
      resources: [.copy("Resources/SileroVAD.mlmodelc"), .copy("Resources/SileroVAD-LICENSE.txt")]),
    .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"]),
  ],
  swiftLanguageModes: [.v6]
)
