// swift-tools-version: 6.2

import PackageDescription

// Swift Package Manager needs this file at the root of the repository. The Swift code is in swift/.
let package = Package(
    name: "Communicate",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
        .visionOS(.v26),
    ],
    products: [
        .library(name: "Communicate", targets: ["Communicate"]),
        .library(name: "CommunicateUI", targets: ["CommunicateUI"]),
        .executable(name: "CommunicateDemo", targets: ["CommunicateDemo"]),
    ],
    targets: [
        .target(name: "Communicate", path: "swift/Sources/Communicate"),
        .target(name: "CommunicateUI", dependencies: ["Communicate"], path: "swift/Sources/CommunicateUI"),
        .executableTarget(
            name: "CommunicateDemo",
            dependencies: ["Communicate", "CommunicateUI"],
            path: "swift/Sources/CommunicateDemo"
        ),
        .testTarget(name: "CommunicateTests", dependencies: ["Communicate", "CommunicateUI"], path: "swift/Tests/CommunicateTests"),
    ],
    swiftLanguageModes: [.v6]
)
