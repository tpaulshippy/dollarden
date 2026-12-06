// swift-tools-version: 5.9
import PackageDescription

// Dollar Den iOS client — SwiftPM layout so the package opens directly in
// Xcode on macOS (File > Open > apps/ios). No third-party dependencies:
// SwiftUI + Foundation + CryptoKit + Security only.
let package = Package(
  name: "DollarDen",
  platforms: [
    .iOS(.v17),
    .macOS(.v14),
  ],
  products: [
    .library(name: "DollarDen", targets: ["DollarDen"]),
    .executable(name: "DollarDenApp", targets: ["DollarDenApp"]),
  ],
  targets: [
    .target(
      name: "DollarDen",
      path: "Sources/DollarDen"
    ),
    .executableTarget(
      name: "DollarDenApp",
      dependencies: ["DollarDen"],
      path: "Sources/DollarDenApp"
    ),
    .testTarget(
      name: "DollarDenTests",
      dependencies: ["DollarDen"],
      path: "Tests/DollarDenTests"
    ),
  ]
)
