// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "unison-fsmonitor-macos",
  platforms: [.macOS(.v12)],
  products: [.executable(name: "unison-fsmonitor", targets: ["Monitor"])],
  targets: [
    .executableTarget(name: "Monitor"),
    .testTarget(name: "MonitorTests", dependencies: ["Monitor"]),
  ]
)
