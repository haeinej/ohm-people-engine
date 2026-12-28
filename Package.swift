// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ohm-people-engine",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PeopleBridges", targets: ["PeopleBridges"]),
        .library(name: "PeopleSDK", targets: ["PeopleSDK"]),
        .executable(name: "people-engine", targets: ["PeopleEngine"]),
        .executable(name: "people-inbox", targets: ["Inbox"]),
        .executable(name: "people-demo", targets: ["Demo"]),
        .executable(name: "people-smoke", targets: ["Smoke"]),
    ],
    targets: [
        .target(name: "PeopleSDK"),
        .target(name: "PeopleBridges", dependencies: ["PeopleSDK"]),
        .executableTarget(name: "PeopleEngine", dependencies: ["PeopleSDK"]),
        .executableTarget(name: "Inbox", dependencies: ["PeopleSDK", "PeopleBridges"]),
        .executableTarget(name: "Demo", dependencies: ["PeopleSDK"]),
        .executableTarget(name: "Smoke", dependencies: ["PeopleSDK", "PeopleBridges"]),
        .testTarget(name: "PeopleSDKTests", dependencies: ["PeopleSDK", "PeopleBridges"]),
    ]
)
