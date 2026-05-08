import SwiftUI
import AppKit
import UniformTypeIdentifiers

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
    @State private var isDropTarget = false
    @State private var uploadingFiles: [String] = []
    @State private var uploadError: String?

    var filtered: [TranscriptRecord] {
        // Pendant recordings live exclusively in the Lifelog view. The
        // Transcripts list shows manual recordings + uploads only.
        let nonPendant = appState.transcripts.filter { $0.source != .pendant }
        if search.isEmpty { return nonPendant }
        return nonPendant.filter {
            $0.title.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Transcripts").font(.title2).bold()
                Spacer()
                Button {
                    pickAndUploadFiles()
                } label: {
                    Label("Upload audio", systemImage: "arrow.up.doc")
                }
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
                Spacer()
                Text("Drag & drop audio files here to transcribe")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 24)

            if !uploadingFiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(uploadingFiles, id: \.self) { name in
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Uploading \(name)…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
            if let err = uploadError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 24)
            }

            if filtered.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                    Text("No transcripts yet").font(.headline)
                    Text("Hit \"New recording\" to capture, or drag an audio file here to transcribe it.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                    HStack {
                        Button("New recording") { appState.selectedView = .new }
                            .buttonStyle(.borderedProminent)
                        Button("Upload audio") { pickAndUploadFiles() }
                            .buttonStyle(.bordered)
                    }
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
        .background(isDropTarget ? Color.accentColor.opacity(0.08) : Color.clear)
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            handleDrop(providers: providers)
            return true
        }
    }

    // MARK: - Upload pipeline

    private func pickAndUploadFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let exts = ["m4a", "mp3", "mp4", "wav", "ogg", "flac", "webm", "aac"]
        panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK {
            uploadFiles(panel.urls)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) {
        var urls: [URL] = []
        let group = DispatchGroup()
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { urls.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            uploadFiles(urls)
        }
    }

    private func uploadFiles(_ urls: [URL]) {
        let supported: Set<String> = ["m4a", "mp3", "mp4", "wav", "ogg", "flac", "webm", "aac"]
        for url in urls where supported.contains(url.pathExtension.lowercased()) {
            Task { await uploadOne(url) }
        }
    }

    private func uploadOne(_ url: URL) async {
        let name = url.lastPathComponent
        await MainActor.run {
            uploadError = nil
            uploadingFiles.append(name)
        }
        defer {
            Task { @MainActor in
                uploadingFiles.removeAll { $0 == name }
            }
        }
        do {
            let key = appState.config.deepgramApiKey
            let result = try await DeepgramREST.transcribeFile(at: url, apiKey: key)
            let id = UUID()
            // Copy the source audio into our recordings dir so the Detail
            // view's audio player has a stable path.
            let dest = Storage.recordingsDir.appendingPathComponent("\(id.uuidString).\(url.pathExtension)")
            try? FileManager.default.copyItem(at: url, to: dest)
            let title = url.deletingPathExtension().lastPathComponent
            let rec = TranscriptRecord(
                id: id,
                title: title,
                sourcePath: url.path,
                audioPath: FileManager.default.fileExists(atPath: dest.path) ? dest.path : url.path,
                audioMime: nil,
                createdAt: Date(),
                duration: result.duration,
                diarized: true,
                paragraphs: result.paragraphs,
                source: .manual
            )
            _ = Storage.saveTranscript(rec)
            await MainActor.run {
                appState.reloadList()
            }
        } catch {
            await MainActor.run {
                uploadError = "\(name): \(error.localizedDescription)"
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
