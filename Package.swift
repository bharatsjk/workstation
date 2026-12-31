// swift-tools-version: 6.0
import PackageDescription

let mode: [SwiftSetting] = [.swiftLanguageMode(.v5), .enableUpcomingFeature("BareSlashRegexLiterals")]
// One target per tool group. Groups depend on WSCore only, never on each other.
let groups = ["WSSystem", "WSFiles", "WSDeveloper", "WSMedia"]

let package = Package(
    name: "Workstation",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "WSCore", swiftSettings: mode, linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "WSCoreTests", dependencies: ["WSCore"], swiftSettings: mode),
        .executableTarget(name: "Workstation",
                          dependencies: ["WSCore"] + groups.map { .init(stringLiteral: $0) },
                          swiftSettings: mode),
        .testTarget(name: "WorkstationTests", dependencies: ["Workstation", "WSFiles"], swiftSettings: mode),
    ] + groups.flatMap { g -> [Target] in [
        .target(name: g, dependencies: ["WSCore"], swiftSettings: mode),
        .testTarget(name: g + "Tests", dependencies: [.init(stringLiteral: g)], swiftSettings: mode),
    ] }
)
