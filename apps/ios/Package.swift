// swift-tools-version: 5.9
import PackageDescription

// Nickel Note iOS client — SwiftPM layout so the package opens directly in
// Xcode on macOS (File > Open > apps/ios). No third-party dependencies:
// SwiftUI + Foundation + CryptoKit + Security only.
let package = Package(
  name: "NickelNote",
  platforms: [
    .iOS(.v17),
  ],
  products: [
    .library(name: "NickelNote", targets: ["NickelNote"]),
  ],
  targets: [
    .target(
      name: "NickelNote",
      path: "Sources/NickelNote"
    ),
    .testTarget(
      name: "NickelNoteTests",
      dependencies: ["NickelNote"],
      path: "Tests/NickelNoteTests"
    ),
  ]
)
