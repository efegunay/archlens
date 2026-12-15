// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "ArchLens",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "archlens", targets: ["archlens"])],
    dependencies: [
        // The major version follows the Swift toolchain (604 = Swift 6.4).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    ],
    targets: [
        .target(name: "ArchLensCore"),
        .target(name: "SwiftAnalyzer", dependencies: [
            "ArchLensCore",
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
        ]),
        .executableTarget(name: "archlens", dependencies: [
            "ArchLensCore",
            "SwiftAnalyzer",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "SwiftAnalyzerTests", dependencies: ["SwiftAnalyzer"]),
    ]
)
