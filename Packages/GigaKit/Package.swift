// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GigaKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GigaKit", targets: ["GigaKit"]),
        .executable(name: "gigakit-dev", targets: ["gigakit-dev"]),
    ],
    targets: [
        // Собирается tools/fetch_onnxruntime.sh из официального NuGet-пакета Microsoft.
        .binaryTarget(name: "onnxruntime", path: "Frameworks/onnxruntime.xcframework"),
        .target(
            name: "GigaKit",
            dependencies: ["onnxruntime"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "gigakit-dev",
            dependencies: ["GigaKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "GigaKitTests",
            dependencies: ["GigaKit"]
        ),
    ]
)
