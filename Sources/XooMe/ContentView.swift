import SwiftUI

struct ContentView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            mainContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: Binding(
            get: { appState.selectedView == .settings },
            set: { if !$0 { appState.selectedView = .transcripts } }
        )) {
            SettingsView()
                .environmentObject(appState)
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch appState.selectedView {
        case .ask:
            AskView()
        case .transcripts:
            DashboardView()
        case .lifelog:
            LifelogView()
        case .new:
            RecordingView()
        case .detail(let id):
            if let rec = appState.transcripts.first(where: { $0.id == id }) {
                DetailView(record: rec)
            } else {
                Text("Transcript not found").foregroundStyle(.secondary)
            }
        case .integration(let name):
            IntegrationPlaceholderView(name: name)
        case .settings:
            // Sheet handles this; show transcripts beneath.
            DashboardView()
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        List(selection: Binding(
            get: { appState.selectedView },
            set: { if let v = $0 { appState.selectedView = v } }
        )) {
            Section {
                NavigationLink(value: NavView.ask) {
                    Label("Ask XooMe AI", systemImage: "sparkles")
                }
                NavigationLink(value: NavView.transcripts) {
                    Label("Transcripts", systemImage: "list.bullet.rectangle")
                }
                NavigationLink(value: NavView.lifelog) {
                    Label("Lifelog", systemImage: "circle.dotted.circle")
                }
            }

            Section("Integrations") {
                NavigationLink(value: NavView.integration("Google")) {
                    Label("Google", systemImage: "g.circle")
                }
                NavigationLink(value: NavView.integration("ChatGPT")) {
                    Label("ChatGPT", systemImage: "circle")
                }
                NavigationLink(value: NavView.integration("Claude")) {
                    Label("Claude", systemImage: "asterisk")
                }
                NavigationLink(value: NavView.integration("Cursor")) {
                    Label("Cursor", systemImage: "diamond")
                }
                NavigationLink(value: NavView.integration("Obsidian")) {
                    Label("Obsidian", systemImage: "hexagon")
                }
            }

            Section("Account") {
                Button {
                    appState.selectedView = .settings
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    Image(systemName: "mic.circle.fill")
                        .foregroundStyle(.purple)
                        .font(.title2)
                    Text("XooMe").font(.headline)
                }
            }
        }
    }
}

struct DashboardView: View {
    @EnvironmentObject var appState: AppState
    @State private var search = ""

    var filtered: [TranscriptRecord] {
        if search.isEmpty { return appState.transcripts }
        return appState.transcripts.filter {
            $0.title.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Transcripts").font(.title2).bold()
                Spacer()
                Button {
                    appState.selectedView = .new
                } label: {
                    Label("New recording", systemImage: "record.circle")
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)

            HStack {
                TextField("Search transcripts…", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            .padding(.horizontal, 24)

            if filtered.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                    Text("No transcripts yet").font(.headline)
                    Text("Hit \"New recording\" to capture a meeting.")
                        .foregroundStyle(.secondary)
                    Button("New recording") {
                        appState.selectedView = .new
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered) { rec in
                    Button {
                        appState.selectedView = .detail(rec.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rec.title).font(.body).bold()
                                HStack(spacing: 8) {
                                    Text(formatDuration(rec.duration))
                                    Text("·")
                                    Text(rec.createdAt.formatted(.relative(presentation: .named)))
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                if rec.summaryMarkdown != nil {
                                    badge("summary", color: .green)
                                }
                                if rec.actionItems != nil {
                                    badge("actions", color: .green)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

private func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    let h = s / 3600
    let m = (s % 3600) / 60
    let ss = s % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, ss) }
    return String(format: "%d:%02d", m, ss)
}

struct AskView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles")
                .font(.system(size: 56))
                .foregroundStyle(.purple)
            Text("Ask XooMe AI").font(.title2).bold()
            Text("Coming soon — chat with all your transcripts as a unified memory bank.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 480)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct IntegrationPlaceholderView: View {
    let name: String
    var body: some View {
        VStack(spacing: 14) {
            Text(name).font(.title2).bold()
            Text("Integration coming soon. The open-source plumbing ships first.")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
