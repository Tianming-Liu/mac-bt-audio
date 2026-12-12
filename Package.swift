// swift-tools-version: 6.0
import Foundation
import PackageDescription

let infoPlistPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Sources/mac-bt-audio/Info.plist").path

let package = Package(
    name: "mac-bt-audio",
    platforms: [.macOS("14.2")],
    products: [
        .library(name: "MacBTAudioCore", targets: ["MacBTAudioCore"]),
        .executable(name: "mac-bt-audio", targets: ["mac-bt-audio"]),
        .executable(name: "MacBTAudioApp", targets: ["MacBTAudioApp"]),
    ],
    targets: [
        .target(name: "CAudioRT", linkerSettings: [.linkedFramework("CoreAudio")]),
        .target(name: "MacBTAudioCore", dependencies: ["CAudioRT"]),
        .executableTarget(
            name: "mac-bt-audio",
            dependencies: ["MacBTAudioCore"],
            exclude: ["Info.plist"],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                "-Xlinker", infoPlistPath,
            ])]
        ),
        .executableTarget(name: "MacBTAudioApp", dependencies: ["MacBTAudioCore"]),
        .testTarget(name: "MacBTAudioAppTests", dependencies: ["MacBTAudioApp", "MacBTAudioCore", "CAudioRT"]),
        .testTarget(name: "MacBTAudioCoreTests", dependencies: ["MacBTAudioCore", "CAudioRT"]),
    ],
    cLanguageStandard: .c11
)
