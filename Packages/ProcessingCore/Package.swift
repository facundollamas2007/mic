// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "ProcessingCore",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [.library(name: "ProcessingCore", targets: ["ProcessingCore"])],
  dependencies: [
    .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["Diarizer"])
  ],
  targets: [
    .target(
      name: "ProcessingCore", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
      resources: [.copy("Resources/models.json")]),
    .testTarget(name: "ProcessingCoreTests", dependencies: ["ProcessingCore"]),
  ],
  swiftLanguageModes: [.v6]
)
