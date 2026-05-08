import SwiftUI
import AppKit
import AVKit

struct DetailView: View {
    @EnvironmentObject var appState: AppState
    @State var record: TranscriptRecord
    @State private var tab: Tab = .transcript
    @State private var generatingNotes = false
    @State private var generatingSummary = false
    @State private var generatingActions = false

    enum Tab: String, CaseIterable, Hashable {
        case transcript = "Transcript"
        case notes = "Notes"
        case summary = "Summary"
        case actions = "Action Items"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Button {
                    appState.selectedView = .transcripts
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)

                TextField("Title", text: $record.title)
                    .textFieldStyle(.plain)
                    .font(.title2.bold())
                    .onChange(of: record.title) { _, _ in persist() }

                Spacer()

                Button("Delete", role: .destructive) {
                    Storage.deleteTranscript(id: record.id)
                    appState.reloadList()
                    appState.selectedView = .transcripts
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Text(formatDuration(record.duration))
                Text("·")
                Text("\(uniqueSpeakers.count) speaker\(uniqueSpeakers.count == 1 ? "" : "s")")
                Text("·")
                Text(record.createdAt.formatted())
            }
            .font(.caption).foregroundStyle(.secondary)

            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 540)

            switch tab {
            case .transcript: transcriptTab
            case .notes: notesTab
            case .summary: summaryTab
            case .actions: actionsTab
            }

            Spacer()
        }
        .padding(24)
    }

    private var uniqueSpeakers: Set<Int> {
        Set(record.paragraphs.map(\.speaker))
    }

    // MARK: Transcript

    private var transcriptTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let audioPath = record.audioPath {
                AudioPlayerView(path: audioPath)
                    .frame(height: 60)
            }
            HStack {
                Button("Copy transcript") { copyTranscript() }
                Spacer()
            }
            generateBar
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(record.paragraphs) { p in
                        VStack(alignment: .leading, spacing: 2) {
                            if uniqueSpeakers.count > 1 {
                                Text(speakerName(for: p.speaker))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(p.text)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            .frame(maxHeight: 480)
        }
    }

    private var generateBar: some View {
        let aiDisabled = appState.config.anthropicApiKey.isEmpty &&
            appState.config.customEndpoint.isEmpty
        return HStack(spacing: 8) {
            generateButton(
                title: "Generate Notes",
                systemImage: "doc.text",
                running: generatingNotes,
                done: record.notesGeneratedAt != nil
            ) {
                tab = .notes
                Task { await generateNotes() }
            }
            generateButton(
                title: "Generate Summary",
                systemImage: "text.alignleft",
                running: generatingSummary,
                done: record.summaryMarkdown != nil
            ) {
                tab = .summary
                Task { await generateSummary() }
            }
            generateButton(
                title: "Generate Action Items",
                systemImage: "checklist",
                running: generatingActions,
                done: record.actionItems != nil
            ) {
                tab = .actions
                Task { await generateActions() }
            }
            Spacer()
            if aiDisabled {
                Text("Add an AI key in Settings")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(aiDisabled)
    }

    @ViewBuilder
    private func generateButton(title: String,
                                systemImage: String,
                                running: Bool,
                                done: Bool,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: done ? "arrow.clockwise" : systemImage)
                }
                Text(running ? "Working…" : (done ? "Re-\(title.lowercased())" : title))
            }
        }
        .buttonStyle(.bordered)
        .disabled(running)
    }

    private func speakerName(for s: Int) -> String {
        record.speakerNames[String(s)] ?? "Speaker \(s)"
    }

    private func copyTranscript() {
        let multi = uniqueSpeakers.count > 1
        let text = record.paragraphs.map { p -> String in
            let label = speakerName(for: p.speaker)
            return multi ? "**\(label):** \(p.text)" : p.text
        }.joined(separator: "\n\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    // MARK: Notes

    private var notesTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let model = record.notesModel, record.notesGeneratedAt != nil {
                    Text("AI-generated · \(model) · editable")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Free-form notes (auto-saved). Click \"Generate Notes\" on the Transcript tab to draft from the audio.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if generatingNotes {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Generating…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            TextEditor(text: $record.notes)
                .font(.body)
                .frame(minHeight: 360)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: record.notes) { _, _ in persist() }
        }
    }

    // MARK: Summary (placeholder — AI integration TBD)

    private var summaryTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Generate summary") {
                    Task { await generateSummary() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.config.anthropicApiKey.isEmpty)
                if let model = record.summaryModel {
                    Text("· \(model)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            ScrollView {
                Text(record.summaryMarkdown ?? "No summary generated yet.")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .textSelection(.enabled)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            .frame(maxHeight: 380)
        }
    }

    private func generateSummary() async {
        generatingSummary = true
        defer { generatingSummary = false }
        do {
            let result = try await AnthropicAI.shared.summarize(
                config: appState.config,
                paragraphs: record.paragraphs,
                speakerNames: record.speakerNames
            )
            record.summaryMarkdown = result.markdown
            record.summaryModel = result.model
            record.summaryGeneratedAt = result.generatedAt
            persist()
        } catch {
            record.summaryMarkdown = "Error: \(error.localizedDescription)"
        }
    }

    private func generateNotes() async {
        generatingNotes = true
        defer { generatingNotes = false }
        do {
            let result = try await AnthropicAI.shared.notes(
                config: appState.config,
                paragraphs: record.paragraphs,
                speakerNames: record.speakerNames
            )
            record.notes = result.markdown
            record.notesModel = result.model
            record.notesGeneratedAt = result.generatedAt
            persist()
        } catch {
            record.notes = "Error generating notes: \(error.localizedDescription)\n\n" + record.notes
        }
    }

    // MARK: Action items (placeholder — AI integration TBD)

    private var actionsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Extract action items") {
                    Task { await generateActions() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.config.anthropicApiKey.isEmpty)
                Spacer()
            }
            if let items = record.actionItems {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !items.team.isEmpty {
                            Text("Team / Group").font(.headline)
                            ForEach(Array(items.team.enumerated()), id: \.offset) { _, it in
                                actionRow(it)
                            }
                        }
                        ForEach(items.byPerson.keys.sorted(), id: \.self) { person in
                            Text(person).font(.headline).padding(.top, 4)
                            ForEach(Array(items.byPerson[person]!.enumerated()), id: \.offset) { _, it in
                                actionRow(it)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                .frame(maxHeight: 380)
            } else {
                Text("No action items extracted yet.")
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
    }

    private func actionRow(_ it: ActionItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("•")
                Text(it.action).bold()
                if let due = it.due {
                    Text("(due \(due))").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !it.context.isEmpty {
                Text(it.context).font(.caption).foregroundStyle(.secondary).padding(.leading, 16)
            }
        }
    }

    private func generateActions() async {
        generatingActions = true
        defer { generatingActions = false }
        do {
            let result = try await AnthropicAI.shared.actionItems(
                config: appState.config,
                paragraphs: record.paragraphs,
                speakerNames: record.speakerNames
            )
            record.actionItems = result.items
            record.actionItemsModel = result.model
            record.actionItemsGeneratedAt = result.generatedAt
            persist()
        } catch {
            // surfaced briefly; we rely on the alert if added
            record.notes += "\n\nAction items error: \(error.localizedDescription)"
        }
    }

    // MARK: Persistence

    private func persist() {
        record = Storage.saveTranscript(record)
        appState.reloadList()
    }
}

struct AudioPlayerView: NSViewRepresentable {
    let path: String

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        if FileManager.default.fileExists(atPath: path) {
            let player = AVPlayer(url: URL(fileURLWithPath: path))
            view.player = player
        }
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        let url = URL(fileURLWithPath: path)
        if (nsView.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            nsView.player = AVPlayer(url: url)
        }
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
