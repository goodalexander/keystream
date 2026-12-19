// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "KeyStream",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "KeyStream", targets: ["KeyStream"]),
        .library(name: "KeyStreamCore", targets: ["KeyStreamCore"]),
        .library(name: "KeyStreamASR", targets: ["KeyStreamASR"]),
        .library(name: "KeyStreamHUD", targets: ["KeyStreamHUD"])
    ],
    dependencies: [
        .package(url: "https://github.com/moonshine-ai/moonshine-swift.git", from: "0.1.6")
    ],
    targets: [
        .target(
            name: "KeyStreamCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "KeyStreamASR",
            dependencies: [
                "KeyStreamCore",
                .product(name: "MoonshineVoice", package: "moonshine-swift")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "KeyStreamHUD",
            dependencies: [
                "KeyStreamCore"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "KeyStream",
            dependencies: [
                "KeyStreamCore",
                "KeyStreamASR",
                "KeyStreamHUD"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "KeyStreamCoreTests",
            dependencies: [
                "KeyStreamCore"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
