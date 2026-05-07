import AppKit
import SwiftUI
import Combine

/// Owns an `NSStatusItem` showing pendant connection state in the menu bar.
/// Left-click → popover with status + actions. Right-click → opens Settings.
@MainActor
final class MenuBarController: NSObject, ObservableObject {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private weak var appState: AppState?
    private var pendant: PendantClient?
    private var cancellables = Set<AnyCancellable>()

    func install(appState: AppState, pendant: PendantClient) {
        guard self.statusItem == nil else { return }  // idempotent
        self.appState = appState
        self.pendant = pendant

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(buttonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.image = NSImage(
                systemSymbolName: "mic.circle.fill",
                accessibilityDescription: "XooMe Pendant"
            )
            button.imagePosition = .imageLeading
        }
        self.statusItem = item

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 320, height: 240)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(appState: appState, pendant: pendant)
        )

        // React to pendant state changes to update the menubar label.
        pendant.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)
        pendant.$batteryPercent
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateLabel() }
            .store(in: &cancellables)

        updateLabel()
    }

    @objc private func buttonClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        switch event.type {
        case .rightMouseUp:
            openSettings()
        default:
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    private func openSettings() {
        bringWindowForward()
        appState?.selectedView = .settings
    }

    private func bringWindowForward() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.isVisible || window.canBecomeMain {
            if window.contentViewController is NSHostingController<AnyView>
                || window.title == "XooMe" {
                window.makeKeyAndOrderFront(nil)
                return
            }
        }
        // Fallback: tell the first reasonable window to come forward.
        NSApp.windows.first { !$0.title.isEmpty }?.makeKeyAndOrderFront(nil)
    }

    private func updateLabel() {
        guard let pendant, let button = statusItem?.button else { return }
        let title: String
        let symbol: String
        switch pendant.state {
        case .connected:
            title = pendant.batteryPercent.map { " \($0)%" } ?? " ✓"
            symbol = "mic.circle.fill"
        case .scanning, .connecting:
            title = ""
            symbol = "mic.circle"
        case .unauthorized:
            title = ""
            symbol = "exclamationmark.triangle.fill"
        case .disconnected, .off:
            title = ""
            symbol = "mic.slash.circle"
        }
        button.title = title
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Pendant: \(pendant.state.rawValue)")
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var pendant: PendantClient

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "mic.circle.fill")
                    .foregroundStyle(.purple)
                    .font(.title3)
                Text("XooMe Pendant").font(.headline)
                Spacer()
                stateBadge
            }
            Divider()

            VStack(alignment: .leading, spacing: 4) {
                if let b = pendant.batteryPercent {
                    HStack {
                        Image(systemName: batteryIcon(b))
                        Text("Battery: \(b)%")
                    }
                }
                if let r = pendant.rssi {
                    HStack {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                        Text("RSSI: \(r) dBm")
                    }
                }
                HStack {
                    Image(systemName: "waveform")
                    Text("Audio: 16 kHz mono Opus").font(.caption).foregroundStyle(.secondary)
                }
            }

            if !pendant.lastEvent.isEmpty {
                Divider()
                Text(pendant.lastEvent)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    pendant.startScan()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    pendant.disconnect()
                } label: {
                    Label("Disconnect", systemImage: "stop.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(pendant.state != .connected)

                Spacer()
            }

            HStack(spacing: 6) {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    appState.selectedView = .lifelog
                } label: {
                    Label("Lifelog", systemImage: "circle.dotted.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    appState.selectedView = .settings
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Text("Quit")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var stateBadge: some View {
        let (text, color): (String, Color) = {
            switch pendant.state {
            case .connected: return ("connected", .green)
            case .connecting: return ("connecting", .yellow)
            case .scanning: return ("scanning", .yellow)
            case .unauthorized: return ("no permission", .red)
            case .disconnected: return ("disconnected", .gray)
            case .off: return ("bluetooth off", .gray)
            }
        }()
        return Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func batteryIcon(_ pct: Int) -> String {
        switch pct {
        case 75...: return "battery.100"
        case 50..<75: return "battery.75"
        case 25..<50: return "battery.50"
        case 10..<25: return "battery.25"
        default: return "battery.0"
        }
    }
}
