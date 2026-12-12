// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mac-bt-audio",
    platforms: [.macOS("14.2")],
    products: [
        .library(name: "MacBTAudioCore", targets: ["MacBTAudioCore"]),
        .executable(name: "mac-bt-audio", targets: ["mac-bt-audio"]),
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
                "-Xlinker", "Sources/mac-bt-audio/Info.plist",
            ])]
        ),
        .testTarget(name: "MacBTAudioCoreTests", dependencies: ["MacBTAudioCore", "CAudioRT"]),
    ],
    cLanguageStandard: .c11
)
