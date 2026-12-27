import ProjectDescription

// The source for Arc's Xcode project: the Mac app, its bundled `arc` command-line tool and the iPhone app.
// `mise run project` generates Arc.xcworkspace and Arc.xcodeproj from this file. Both are ignored by Git, so
// change targets and settings here, not in Xcode. The code the apps share is in Package.swift.

/// Leaves out the iPhone app, which needs the private Fiddlesticks package. Set ARC_MAC_ONLY=1 without access to it.
let macOnly = Environment.arcMacOnly.getBoolean(default: false)

// scripts/project.sh passes these from .local/signing.env. The placeholders build without an Apple account.
let teamID = Environment.arcTeamId.getString(default: "")
let containerID = Environment.arcContainerId.getString(default: "iCloud.com.example.arc")

func signingValues(defaultBundleID: String) -> SettingsDictionary {
    [
        "ARC_TEAM_ID": .string(teamID),
        "ARC_BUNDLE_ID": .string(Environment.arcBundleId.getString(default: defaultBundleID)),
        "ARC_CONTAINER_ID": .string(containerID),
    ]
}

// MARK: - Mac

/// Signs ad hoc by default, without CloudKit. The Mac tasks override the ARC_MAC_* values for Apple Development
/// and Developer ID builds: overriding CODE_SIGN_* on the command line would also reach the package targets.
let macSigning: SettingsDictionary = signingValues(defaultBundleID: "org.arc-tracker.arc").merging([
    "ARC_MAC_CODE_SIGN_IDENTITY": "-",
    "ARC_MAC_CODE_SIGN_FLAGS": "--timestamp=none",
    "ARC_MAC_HARDENED_RUNTIME": "NO",
    "ARC_MAC_TEAM_ID": "",
    "CODE_SIGN_STYLE": "Manual",
    "CODE_SIGN_IDENTITY": "$(ARC_MAC_CODE_SIGN_IDENTITY)",
    "OTHER_CODE_SIGN_FLAGS": "$(ARC_MAC_CODE_SIGN_FLAGS)",
    "ENABLE_HARDENED_RUNTIME": "$(ARC_MAC_HARDENED_RUNTIME)",
    "DEVELOPMENT_TEAM": "$(ARC_MAC_TEAM_ID)",
    // The entitlements files are complete, and an ad hoc build has none.
    "CODE_SIGN_INJECT_BASE_ENTITLEMENTS": "NO",
])

let macTargets: [Target] = [
    // Not named Arc: it would collide with the `arc` tool on a case-insensitive disk.
    .target(
        name: "ArcMac",
        destinations: .macOS,
        product: .app,
        productName: "Arc",
        bundleId: "$(ARC_BUNDLE_ID)",
        deploymentTargets: .macOS("26.0"),
        infoPlist: .file(path: "Resources/Info.plist"),
        sources: ["macOS/App/**/*.swift"],
        resources: ["Resources/AppIcon.icns"],
        copyFiles: [
            .wrapper(name: "Embed arc", subpath: "Contents/Helpers", files: [.buildProduct(name: "ArcTool")])
        ],
        dependencies: [
            .target(name: "ArcTool"),
            .package(product: "ArcApp"),
        ],
        settings: .settings(
            base: macSigning.merging([
                "EXECUTABLE_NAME": "ArcApp",
                "PRODUCT_MODULE_NAME": "ArcMacShell",
                "ENABLE_DEBUG_DYLIB": "NO",
                // Empty without CloudKit signing.
                "ARC_MAC_CONTAINER_ID": "",
                "ARC_MAC_ENTITLEMENTS": "",
                "ARC_MAC_PROVISIONING_PROFILE": "",
                "CODE_SIGN_ENTITLEMENTS": "$(ARC_MAC_ENTITLEMENTS)",
                "PROVISIONING_PROFILE_SPECIFIER": "$(ARC_MAC_PROVISIONING_PROFILE)",
            ])
        )
    ),
    .target(
        // Not named ArcCLI: that is the package module holding the commands.
        name: "ArcTool",
        destinations: .macOS,
        product: .commandLineTool,
        productName: "arc",
        bundleId: "$(ARC_BUNDLE_ID).cli",
        deploymentTargets: .macOS("26.0"),
        infoPlist: nil,
        sources: ["macOS/CLI/**/*.swift"],
        dependencies: [
            .package(product: "ArcCLI")
        ],
        settings: .settings(
            base: macSigning.merging([
                // Xcode would add an application identifier, and macOS kills a tool that has one without a profile.
                "ENTITLEMENTS_REQUIRED": "NO"
            ])
        )
    ),
]

// MARK: - iPhone and iPad

/// Automatic Development signing by default. ios-testflight overrides the ARC_* values to sign with the
/// App Store profile.
let iOSSigning: SettingsDictionary = signingValues(defaultBundleID: "com.example.arc").merging([
    "ARC_CODE_SIGN_STYLE": "Automatic",
    "ARC_CODE_SIGN_IDENTITY": "Apple Development",
    "ARC_PROVISIONING_PROFILE": "",
    "CODE_SIGN_STYLE": "$(ARC_CODE_SIGN_STYLE)",
    "CODE_SIGN_IDENTITY": "$(ARC_CODE_SIGN_IDENTITY)",
    "PROVISIONING_PROFILE_SPECIFIER": "$(ARC_PROVISIONING_PROFILE)",
    "DEVELOPMENT_TEAM": "$(ARC_TEAM_ID)",
])

let iOSDestinations: Destinations = [.iPhone, .iPad, .macWithiPadDesign, .appleVisionWithiPadDesign]

let iOSTargets: [Target] = [
    // Not named ArcMobile: that is the package module holding the screens.
    .target(
        name: "ArciOS",
        destinations: iOSDestinations,
        product: .app,
        bundleId: "$(ARC_BUNDLE_ID)",
        deploymentTargets: .iOS("26.0"),
        infoPlist: .file(path: "iOS/App/Info.plist"),
        sources: ["iOS/App/**/*.swift"],
        resources: ["iOS/App/Assets.xcassets"],
        entitlements: .file(path: "iOS/App/ArcMobile.entitlements"),
        dependencies: [
            .package(product: "ArcMobile"),
            .package(product: "Fiddlesticks"),
        ],
        settings: .settings(
            base: iOSSigning.merging([
                // Development push and CloudKit environments; ios-testflight overrides both.
                "ARC_APS_ENVIRONMENT": "development",
                "ARC_ICLOUD_ENVIRONMENT": "Development",
                // Bug reports name the commit they were built from. The ios-* mise tasks set it.
                "FIDDLESTICKS_GIT_COMMIT": "",
                "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
                "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
            ])
        )
    ),
    .target(
        name: "ArcMobileUITests",
        destinations: iOSDestinations,
        product: .uiTests,
        bundleId: "$(ARC_BUNDLE_ID).uitests",
        deploymentTargets: .iOS("26.0"),
        infoPlist: .default,
        sources: ["iOS/UITests/**/*.swift"],
        dependencies: [.target(name: "ArciOS")],
        settings: .settings(base: iOSSigning)
    ),
]

// MARK: - Project

let macScheme: Scheme = .scheme(
    name: "Arc",
    buildAction: .buildAction(targets: ["ArcMac"]),
    runAction: .runAction(configuration: .debug, executable: "ArcMac"),
    archiveAction: .archiveAction(configuration: .release),
    profileAction: .profileAction(configuration: .release, executable: "ArcMac"),
    analyzeAction: .analyzeAction(configuration: .debug)
)

let iOSScheme: Scheme = .scheme(
    name: "ArcMobile",
    buildAction: .buildAction(targets: ["ArciOS"]),
    testAction: .targets(["ArcMobileUITests"], configuration: .debug),
    runAction: .runAction(configuration: .debug, executable: "ArciOS"),
    archiveAction: .archiveAction(configuration: .release),
    profileAction: .profileAction(configuration: .release, executable: "ArciOS"),
    analyzeAction: .analyzeAction(configuration: .debug)
)

// In-app issue reporting (private package). Reports are filed as tickets in the Arc project.
let fiddlesticks: Package = .remote(
    url: "https://github.com/subdigital/fiddlesticks.git", requirement: .upToNextMajor(from: "0.1.1"))

let project = Project(
    name: "Arc",
    options: .options(
        automaticSchemesOptions: .disabled,
        disableBundleAccessors: true,
        disableSynthesizedResourceAccessors: true
    ),
    packages: [.local(path: ".")] + (macOnly ? [] : [fiddlesticks]),
    settings: .settings(base: [
        "SWIFT_VERSION": "6.0",
        "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
        "GCC_TREAT_WARNINGS_AS_ERRORS": "YES",
        "MARKETING_VERSION": "0.1.0",
        "CURRENT_PROJECT_VERSION": "1",
        "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "DEAD_CODE_STRIPPING": "YES",
    ]),
    targets: macTargets + (macOnly ? [] : iOSTargets),
    schemes: [macScheme] + (macOnly ? [] : [iOSScheme])
)
