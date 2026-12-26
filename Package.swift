// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LogDuck",
    // async/await back-deploys to these versions via the Swift 5.5 concurrency
    // runtime, so there is no reason to require anything newer.
    platforms: [
        .iOS(.v13),
        .macOS(.v10_15),
        .tvOS(.v13),
        .watchOS(.v6),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "LogDuck", targets: ["LogDuck"])
    ],
    targets: [
        .target(
            name: "LogDuck",
            // The privacy manifest Apple requires of an SDK that touches a
            // "required reason" API (UserDefaults, and the system uptime that
            // times a send) and that collects data an app must declare. Xcode merges it into the
            // app's privacy report.
            resources: [.process("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(name: "LogDuckTests", dependencies: ["LogDuck"]),
    ]
)
