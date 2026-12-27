// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Arc",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "arc", targets: ["arc"]),
        // Libraries for the app and command-line targets in Project.swift.
        .library(name: "ArcApp", targets: ["ArcApp"]),
        .library(name: "ArcCLI", targets: ["ArcCLI"]),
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
        // The iOS screens. The app target in iOS/ is only the shell around ArcMobileRoot.
        .target(
            name: "ArcMobile",
            dependencies: ["ArcCore", "ArcMarkdown", "ArcSync", "ArcUI", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        // The `arc` commands.
        .target(
            name: "ArcCLI",
            dependencies: [
                "ArcAgentKit",
                "ArcCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/arc"
        ),
        // For the command-line tests. Project.swift builds the copy inside Arc.app from the same file.
        .executableTarget(name: "arc", dependencies: ["ArcCLI"], path: "macOS/CLI"),
        // The Mac app's windows and screens. The app target in macOS/ is only the shell.
        .target(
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
