// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "SyncCore",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [
    .library(name: "SyncCore", targets: ["SyncCore"]),
    .library(name: "ConversationCore", targets: ["ConversationCore"]),
  ],
  dependencies: [.package(path: "../CaptureCore")],
  targets: [
    .target(name: "SyncCore", dependencies: ["CaptureCore"]),
    .target(name: "ConversationCore", dependencies: ["SyncCore"]),
    .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"]),
    .testTarget(
      name: "ConversationCoreTests", dependencies: ["ConversationCore"], resources: [.copy("Resources/cases.json")]),
  ],
  swiftLanguageModes: [.v6]
)
