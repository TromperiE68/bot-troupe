// swift-tools-version: 5.9
import Foundation
import PackageDescription

let cltTestingPluginDir = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSwiftSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltTestingPluginDir)
    ? [.unsafeFlags(["-plugin-path", cltTestingPluginDir])]
    : []

let package = Package(
    name: "OrcaPetStage",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "OrcaPetStageCore", targets: ["OrcaPetStageCore"]),
        .executable(name: "OrcaPetStage", targets: ["OrcaPetStage"]),
        .executable(name: "StageHelper", targets: ["StageHelper"])
    ],
    targets: [
        .target(
            name: "OrcaPetStageCore",
            path: "Sources/OrcaPetStageCore",
            resources: [
                .copy("Resources/VFX")
            ]
        ),
        .executableTarget(
            name: "OrcaPetStage",
            dependencies: ["OrcaPetStageCore"],
            path: "Sources/OrcaPetStage"
        ),
        .executableTarget(
            name: "StageHelper",
            dependencies: ["OrcaPetStageCore"],
            path: "Sources/StageHelper"
        ),
        .testTarget(
            name: "OrcaPetStageCoreTests",
            dependencies: ["OrcaPetStageCore"],
            path: "Tests/OrcaPetStageCoreTests",
            swiftSettings: testSwiftSettings
        )
    ]
)
