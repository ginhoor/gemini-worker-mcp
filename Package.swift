// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "GeminiWorker",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .library(name: "GeminiWorkerCore", targets: ["GeminiWorkerCore"]),
    .executable(name: "GeminiWorker", targets: ["GeminiWorker"]),
  ],
  targets: [
    .target(
      name: "GeminiWorkerCore",
      path: "App",
      exclude: [
        "Icon.png",
        "LICENSE",
      ],
      linkerSettings: [
        .linkedLibrary("sqlite3")
      ]
    ),
    .executableTarget(
      name: "GeminiWorker",
      dependencies: ["GeminiWorkerCore"],
      path: "Entry"
    ),
    .testTarget(
      name: "GeminiWorkerTests",
      dependencies: ["GeminiWorkerCore"],
      path: "tests/GeminiWorkerTests"
    ),
  ]
)
