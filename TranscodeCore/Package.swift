// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "TranscodeCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "TranscodeCore", targets: ["TranscodeCore"]),
        .library(name: "TranscodeFixtures", targets: ["TranscodeFixtures"]),
        .executable(name: "transcodectl", targets: ["transcodectl"]),
    ],
    targets: [
        .target(name: "TranscodeCore", swiftSettings: strict),
        .target(name: "TranscodeFixtures", dependencies: ["TranscodeCore"], swiftSettings: strict),
        .executableTarget(name: "transcodectl", dependencies: ["TranscodeCore", "TranscodeFixtures"], swiftSettings: strict),
        .testTarget(
            name: "TranscodeCoreTests",
            dependencies: ["TranscodeCore", "TranscodeFixtures"],
            swiftSettings: strict
        ),
    ]
)
