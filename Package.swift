// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MidnightOil",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MidnightOil",
            path: "Sources/MidnightOil",
            // Every moving part here — IOKit run-loop sources, Timers, NSMenu — is
            // main-thread only. Swift 6 strict isolation adds ceremony without
            // catching anything real in a single-threaded menu bar app.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MidnightOilTests",
            dependencies: ["MidnightOil"],
            path: "Tests/MidnightOilTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
