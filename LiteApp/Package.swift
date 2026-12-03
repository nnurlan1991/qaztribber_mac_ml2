// swift-tools-version: 6.0
import PackageDescription

// Облегчённый транскрибер: один экран, файл или микрофон → текст. Без авторизации, истории и диктовки.
// Собирается без Xcode (только Command Line Tools): LiteApp/build_app.sh.
let package = Package(
    name: "QaztribberLite",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../Packages/GigaKit")],
    targets: [
        .executableTarget(
            name: "QaztribberLite",
            dependencies: [.product(name: "GigaKit", package: "GigaKit")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
    ]
)
