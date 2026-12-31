// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Vox",
  platforms: [.macOS(.v15)],
  targets: [
    .executableTarget(name: "Vox"),
    .testTarget(name: "VoxTests", dependencies: ["Vox"]),
  ],
  swiftLanguageModes: [.v5]
)
