// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Nolla",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "NollaCore", targets: ["NollaCore"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.6.0"),
    ],
    targets: [
        .target(name: "NollaCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "Nolla", dependencies: ["NollaCore"], exclude: ["Phone"],
                          swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "NollaCoreTests", dependencies: ["NollaCore", "Nolla"]),
    ]
)
