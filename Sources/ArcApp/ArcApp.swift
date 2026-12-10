import AppKit
import ArcCore
import ArcSync
import SwiftUI
import ArcUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Always dark, whatever the system appearance is; this also covers sheets, menus and popovers.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // Launched outside a .app bundle (swift run, or Xcode running the bare executable), the
        // process defaults to a background policy: no Dock icon, no key window, no keyboard focus.
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        guard !CommandLine.arguments.contains(TrackerSyncDevelopmentUI.flag),
              !CommandLine.arguments.contains(TrackerSyncProductionUI.flag),
              ProcessInfo.processInfo.environment["ARC_SYNC_PREVIEW_SESSION"] != nil else { return }
        Task { @concurrent in
            guard let container = try? TrackerSyncDevelopment.signedDevelopmentContainer() else { return }
            if await CloudKitZoneBootstrap(containerIdentifier: container).bootstrap() == .ready {
                await CloudKitTicketSyncPreview.startIfConfigured()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
@MainActor
private enum ArcAppEntryPoint {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains(TrackerSyncProductionSmoke.flag) {
            do {
                try await TrackerSyncProductionSmoke.run(arguments: arguments)
            } catch {
                let message = (error as? ArcError)?.message ?? String(describing: error)
                FileHandle.standardError.write(Data("Production smoke stopped: \(message)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if arguments.contains(TrackerSyncDevelopment.flag) {
            await TrackerSyncDevelopment.run(arguments: arguments)
            return
        }
        ArcApp.main()
    }
}

struct ArcApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel?
    @State private var keyboard: AppKeyboardMonitor?
    @State private var startupError: String?
    @State private var showingDataSelectionWarning = false
    private var dataSelectionWarning: String?

    init() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let model: AppModel
            if arguments.contains(TrackerSyncDevelopmentUI.flag) {
                let (store, session) = try TrackerSyncDevelopmentUI.open(arguments: arguments)
                model = AppModel(store: store, trackerSync: session)
            } else if arguments.contains(TrackerSyncProductionUI.flag) || arguments.contains(TrackerSyncProductionUI.prepareFlag) {
                let (store, session) = try TrackerSyncProductionUI.open(arguments: arguments)
                model = AppModel(store: store, trackerSync: session)
            } else {
                let launch = try TrackerSyncProductionUI.openNormal()
                model = AppModel(store: launch.store, trackerSync: launch.session)
                dataSelectionWarning = launch.warning
                _showingDataSelectionWarning = State(initialValue: launch.warning != nil)
            }
            if model.trackerSync?.dataSelection?.current != .iCloud { model.persistNavigation() }
            model.start()
            let keyboard = AppKeyboardMonitor(app: model)
            keyboard.install()
            _keyboard = State(initialValue: keyboard)
            _model = State(initialValue: model)
        } catch {
            _startupError = State(initialValue: (error as? ArcError)?.message ?? error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup("Arc") {
            Group {
                if let model {
                    MainWindow().environment(model)
                        .alert("Using This Mac’s Arc Data", isPresented: $showingDataSelectionWarning) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text(dataSelectionWarning ?? "")
                        }
                } else {
                    StartupErrorView(message: startupError ?? "Arc could not open its database.")
                }
            }
            .frame(minWidth: 820, minHeight: 480)
            .preferredColorScheme(.dark)
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Task") {
                    model?.creation = CreationRequest(projectID: nil)
                }
                .keyboardShortcut("n")
                Button("New Project") {
                    model?.projectEditor = ProjectEditorRequest(mode: .create)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Open Ticket…") {
                    model?.showingSearch = true
                }
                .keyboardShortcut("o")
            }
            CommandGroup(after: .sidebar) {
                Button("Back") { model?.navigateBack() }
                    .keyboardShortcut("[")
                    .disabled(!(model?.canGoBack ?? false))
                Button("Forward") { model?.navigateForward() }
                    .keyboardShortcut("]")
                    .disabled(!(model?.canGoForward ?? false))
            }
            CommandGroup(after: .toolbar) {
                Button("Switch Between List and Board") {
                    model?.requestLayoutToggle()
                }
                .keyboardShortcut("b")

                Button("Copy Ticket ID") {
                    Task { await model?.copyTicketIdentifier() }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(model?.ticketIDForCopy == nil)

                Button("Copy Markdown Link") {
                    Task { await model?.copyTicketMarkdownLink() }
                }
                .disabled(model?.ticketIDForCopy == nil)
            }
        }

        .commands {
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") { model?.showingShortcuts = true }
                    .keyboardShortcut("/", modifiers: [.command, .shift])
            }
        }

        Settings {
            if let model {
                SettingsView().environment(model).preferredColorScheme(.dark)
            }
        }
    }
}

private struct StartupErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Text("Arc can't open its database").font(.system(size: 15, weight: .semibold))
            Text(message).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bgContent)
    }
}
