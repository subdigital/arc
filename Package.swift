// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Arc",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "arc", targets: ["arc"]),
        .executable(name: "ArcApp", targets: ["ArcApp"]),
        // Libraries shared with the iOS app project.
        .library(name: "ArcCore", targets: ["ArcCore"]),
        .library(name: "ArcMarkdown", targets: ["ArcMarkdown"]),
        .library(name: "ArcSync", targets: ["ArcSync"]),
        .library(name: "ArcUI", targets: ["ArcUI"]),
        .library(name: "ArcMobile", targets: ["ArcMobile"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.11.1"),
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1"),
        .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.9.0"),
        .package(url: "https://github.com/appstefan/HighlightSwift", exact: "1.1.0"),
    ],
    targets: [
        .target(
            name: "ArcCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Markdown", package: "swift-markdown"),
            ]
        ),
        .target(
            name: "ArcAgentKit",
            dependencies: [
                "ArcCore",
                .product(name: "MCP", package: "swift-sdk"),
            ]
        ),
        .target(
            name: "ArcMarkdown",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "HighlightSwift", package: "HighlightSwift"),
            ]
        ),
        .target(
            name: "ArcSync",
            dependencies: ["ArcCore", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .target(
            name: "ArcUI",
            dependencies: ["ArcCore", "ArcMarkdown", "ArcSync", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        // The iOS screens. iOS/ArcMobile.xcodeproj is only the app shell around ArcMobileRoot.
        .target(
            name: "ArcMobile",
            dependencies: ["ArcCore", "ArcMarkdown", "ArcSync", "ArcUI", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(
            name: "arc",
            dependencies: [
                "ArcAgentKit",
                "ArcCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "ArcApp",
            dependencies: [
                "ArcCore", "ArcAgentKit", "ArcMarkdown", "ArcSync", "ArcUI",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(name: "ArcCoreTests", dependencies: ["ArcCore"]),
        .testTarget(name: "ArcAgentKitTests", dependencies: ["ArcAgentKit", "ArcCore", "arc"]),
        .testTarget(name: "ArcMarkdownTests", dependencies: ["ArcMarkdown"]),
        .testTarget(name: "ArcSyncTests", dependencies: ["ArcSync", "ArcCore"]),
        .testTarget(name: "ArcUITests", dependencies: ["ArcUI", "ArcCore", "ArcSync"]),
        .testTarget(name: "ArcMobileTests", dependencies: ["ArcMobile", "ArcSync"]),
        .testTarget(name: "ArcAppTests", dependencies: ["ArcApp", "ArcCore", "ArcSync", "ArcUI"]),
    ],
    swiftLanguageModes: [.v6]
)

// Warnings are build failures. Fix the cause; don't silence it without a strong reason.
for target in package.targets where target.type != .binary {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}
