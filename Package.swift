// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "ArchLens",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "archlens", targets: ["archlens"])],
    dependencies: [
        // The major version follows the Swift toolchain (604 = Swift 6.4).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        // swift-6.4.2-RELEASE: no version tags, and a branch dependency of its own, so by revision.
        .package(url: "https://github.com/swiftlang/indexstore-db.git",
                 revision: "64aa0b26913249c4e7c21d351a215fba02702003"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    ],
    targets: [
        .target(name: "ArchLensCore"),
        .target(name: "SwiftAnalyzer", dependencies: [
            "ArchLensCore",
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
            .product(name: "IndexStore", package: "indexstore-db"),
        ]),
        .executableTarget(name: "archlens", dependencies: [
            "ArchLensCore",
            "SwiftAnalyzer",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ], resources: [.embedInCode("Web/index.html")]),
        .testTarget(name: "ArchLensTests", dependencies: ["archlens", "ArchLensCore", "SwiftAnalyzer", .product(name: "SwiftParser", package: "swift-syntax")]),
        .testTarget(name: "SwiftAnalyzerTests", dependencies: ["SwiftAnalyzer"]),
    ]
)
