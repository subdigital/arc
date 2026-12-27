# Working on Arc

## Project

- `Project.swift` (Tuist) declares the app targets, build settings and signing. `Arc.xcworkspace` and `Arc.xcodeproj` are generated and ignored by Git: never edit or commit them.
- Shared code and both apps' screens are in `Package.swift`. Keep the shells in `macOS/` and `iOS/` thin, and use `mise run test` for the quick check.
- After changing signing in `Project.swift`, `macOS/*.entitlements` or `scripts/`, run `sh Tests/Scripts/signing_test.sh`.

## Swift style

- Use Apple's `swift-format` from the selected Xcode toolchain (`xcrun swift-format`), not the separate SwiftFormat tool.
- `.swift-format` at the repository root is the formatting source of truth: four-space indentation and a 120-column target. Do not override it with personal or agent-specific formatting rules.
- Before finishing Swift changes, format every Swift file you created or edited, then check those same files:

  ```sh
  mise run format -- Sources/ArcCore/Example.swift Tests/ArcCoreTests/ExampleTests.swift
  mise run format-check -- Sources/ArcCore/Example.swift Tests/ArcCoreTests/ExampleTests.swift
  ```

  Without mise, use `scripts/format.sh <paths...>` and `scripts/format.sh --check <paths...>`.
- Commands without paths process all project Swift sources, including the package and project manifests, app shells, tests, and scripts. Do not format generated files or dependencies under `.build/` or `build/`.
- Project Swift sources have a shared formatting baseline. Keep future formatting changes limited to files touched by the task; do not mix a repository-wide style migration into an unrelated change.
- Fix remaining lint findings in touched files; do not weaken the shared configuration to silence them.
- Run the relevant tests after changing Swift code (`mise run test` for the package suite). Formatting does not replace testing.
