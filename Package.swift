// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Skydive",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "Skydive", targets: ["Skydive"]),
        .executable(name: "SkydiveEngine", targets: ["SkydiveEngine"])
    ],
    dependencies: [
        .package(url: "https://github.com/srav001/cohere-metal", revision: "7106cb6117c6bc922780ef7d456ee28f545f141a")
    ],
    targets: [
        .target(name: "SkydiveCore"),
        .target(name: "SkydiveGemma"),
        .executableTarget(name: "SkydiveEngine", dependencies: ["SkydiveGemma"]),
        .target(name: "SkydiveSpeech", dependencies: ["SkydiveCore", .product(name: "CohereMetal", package: "cohere-metal")]),
        .target(name: "SkydiveMac", dependencies: ["SkydiveCore", "SkydiveGemma"]),
        .executableTarget(name: "Skydive", dependencies: ["SkydiveCore", "SkydiveMac", "SkydiveSpeech"]),
        .testTarget(name: "SkydiveTests", dependencies: ["Skydive", "SkydiveCore", "SkydiveMac"]),
        .testTarget(name: "SkydiveCoreTests", dependencies: ["SkydiveCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SkydiveMacTests", dependencies: [
            "SkydiveMac", "SkydiveCore", "SkydiveGemma", "SkydiveSpeech", .product(name: "CohereMetal", package: "cohere-metal")
        ]),
        .testTarget(name: "SkydiveGemmaTests", dependencies: ["SkydiveGemma"]),
        .testTarget(name: "SkydiveSpeechTests", dependencies: [
            "SkydiveSpeech", "SkydiveCore", "SkydiveMac", "Skydive", .product(name: "CohereMetal", package: "cohere-metal")
        ])
    ]
)
