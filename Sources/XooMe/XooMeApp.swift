import SwiftUI

@main
struct XooMeApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var pendant = PendantClient()
    @StateObject private var menuBar = MenuBarController()
    @StateObject private var pendantSync: PendantSyncController
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Construct the shared instances first so both StateObject wrappers
        // and the sync controller see the same PendantClient + AppState refs.
        let p = PendantClient()
        let a = AppState()
        _pendant = StateObject(wrappedValue: p)
        _appState = StateObject(wrappedValue: a)
        _pendantSync = StateObject(wrappedValue: PendantSyncController(pendant: p, appState: a))
    }

    var body: some Scene {
        WindowGroup("XooMe") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(pendant)
                .environmentObject(pendantSync)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear {
                    menuBar.install(appState: appState, pendant: pendant)
                    // Honor the user's preference: only init BLE when explicitly enabled.
                    if appState.config.pendantEnabled {
                        pendant.enable()
                    }
                }
                .onChange(of: appState.config.pendantEnabled) { _, enabled in
                    if enabled { pendant.enable() } else { pendant.disable() }
                }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Recording") {
                    appState.selectedView = .new
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appState.selectedView = .settings
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedView: NavView = .transcripts
    @Published var config: AppConfig = Storage.loadConfig()
    @Published var transcripts: [TranscriptRecord] = Storage.listTranscripts()
    @Published var selectedTranscriptID: UUID?

    func reloadList() {
        transcripts = Storage.listTranscripts()
    }

    func saveConfig() {
        Storage.saveConfig(config)
    }
}

enum NavView: Hashable {
    case ask
    case transcripts
    case lifelog
    case new
    case detail(UUID)
    case integration(String)
    case settings
}

/// Keeps the app alive when the main window closes — the menu-bar status
/// item should remain functional even with no windows open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}
