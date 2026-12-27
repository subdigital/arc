import ProjectDescription

// The source for the iOS app's Xcode project. `mise run ios-project` generates ArcMobile.xcworkspace and
// ArcMobile.xcodeproj from this file. Both are ignored by Git, so change settings here, not in Xcode.

/// Signing values. scripts/ios.sh passes them from .local/signing.env as TUIST_ARC_* variables. The
/// placeholders let a clean checkout build for the simulator without an Apple Developer account.
let signingValues: SettingsDictionary = [
    "ARC_TEAM_ID": .string(Environment.arcTeamId.getString(default: "")),
    "ARC_BUNDLE_ID": .string(Environment.arcBundleId.getString(default: "com.example.arc")),
    "ARC_CONTAINER_ID": .string(Environment.arcContainerId.getString(default: "iCloud.com.example.arc")),
]

/// Automatic Development signing by default. ios-testflight overrides the ARC_* values to sign with the
/// App Store profile: overriding CODE_SIGN_* on the command line would also reach the package targets.
let signing: SettingsDictionary = signingValues.merging([
    "ARC_CODE_SIGN_STYLE": "Automatic",
    "ARC_CODE_SIGN_IDENTITY": "Apple Development",
    "ARC_PROVISIONING_PROFILE": "",
    "CODE_SIGN_STYLE": "$(ARC_CODE_SIGN_STYLE)",
    "CODE_SIGN_IDENTITY": "$(ARC_CODE_SIGN_IDENTITY)",
    "PROVISIONING_PROFILE_SPECIFIER": "$(ARC_PROVISIONING_PROFILE)",
    "DEVELOPMENT_TEAM": "$(ARC_TEAM_ID)",
])

let destinations: Destinations = [.iPhone, .iPad, .macWithiPadDesign, .appleVisionWithiPadDesign]
let deploymentTargets: DeploymentTargets = .iOS("26.0")

let project = Project(
    name: "ArcMobile",
    options: .options(
        automaticSchemesOptions: .disabled,
        disableBundleAccessors: true,
        disableSynthesizedResourceAccessors: true
    ),
    packages: [
        .local(path: ".."),
        // In-app issue reporting (private package). Reports are filed as tickets in the Arc project.
        .remote(url: "https://github.com/subdigital/fiddlesticks.git", requirement: .upToNextMajor(from: "0.1.1")),
    ],
    settings: .settings(base: [
        "SWIFT_VERSION": "6.0",
        "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
        "GCC_TREAT_WARNINGS_AS_ERRORS": "YES",
        "MARKETING_VERSION": "0.1.0",
        "CURRENT_PROJECT_VERSION": "1",
        "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "DEAD_CODE_STRIPPING": "YES",
    ]),
    targets: [
        // Not named ArcMobile: that is the package module holding the screens.
        .target(
            name: "ArciOS",
            destinations: destinations,
            product: .app,
            bundleId: "$(ARC_BUNDLE_ID)",
            deploymentTargets: deploymentTargets,
            infoPlist: .file(path: "App/Info.plist"),
            sources: ["App/**/*.swift"],
            resources: ["App/Assets.xcassets"],
            entitlements: .file(path: "App/ArcMobile.entitlements"),
            dependencies: [
                .package(product: "ArcMobile"),
                .package(product: "Fiddlesticks"),
            ],
            settings: .settings(
                base: signing.merging([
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
            destinations: destinations,
            product: .uiTests,
            bundleId: "$(ARC_BUNDLE_ID).uitests",
            deploymentTargets: deploymentTargets,
            infoPlist: .default,
            sources: ["UITests/**/*.swift"],
            dependencies: [.target(name: "ArciOS")],
            settings: .settings(base: signing)
        ),
    ],
    schemes: [
        .scheme(
            name: "ArcMobile",
            buildAction: .buildAction(targets: ["ArciOS"]),
            testAction: .targets(["ArcMobileUITests"], configuration: .debug),
            runAction: .runAction(configuration: .debug, executable: "ArciOS"),
            archiveAction: .archiveAction(configuration: .release),
            profileAction: .profileAction(configuration: .release, executable: "ArciOS"),
            analyzeAction: .analyzeAction(configuration: .debug)
        )
    ]
)
