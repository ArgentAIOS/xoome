import SwiftUI

/// Pendant recordings, date-grouped. Shows synced + pending entries.
/// The actual BLE sync controller lands in Stage 2; this view is wired
/// to read from `Storage` so it lights up automatically once records
/// with `source == .pendant` start appearing.
struct LifelogView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var pendantSync: PendantSyncController
    @State private var isSyncing = false
    @State private var expandedEncounters: Set<String> = []

    var pendantRecords: [TranscriptRecord] {
        appState.transcripts
            .filter { $0.source == .pendant }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Time-gap encounter clustering. Two recordings within `maxGap` belong
    /// to the same encounter — a coarse first pass over the full algorithm
    /// in [[Encounter Detection]]. Speaker / topic similarity layers on later.
    var encounters: [Encounter] {
        let maxGap: TimeInterval = 5 * 60
        var out: [Encounter] = []
        for rec in pendantRecords {
            let endOfRec = rec.createdAt.addingTimeInterval(rec.duration)
            if let last = out.last,
               rec.createdAt.timeIntervalSince(last.endedAt) <= maxGap {
                var updated = last
                updated.recordings.append(rec)
                updated.endedAt = endOfRec
                out[out.count - 1] = updated
            } else {
                out.append(Encounter(
                    id: rec.id.uuidString,
                    startedAt: rec.createdAt,
                    endedAt: endOfRec,
                    recordings: [rec]
                ))
            }
        }
        return out.reversed()
    }

    var groupedByDay: [(Date, [Encounter])] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: encounters) { e in
            cal.startOfDay(for: e.startedAt)
        }
        return groups.sorted { $0.key > $1.key }
    }

    struct Encounter: Identifiable {
        let id: String   // first recording's UUID string
        var startedAt: Date
        var endedAt: Date
        var recordings: [TranscriptRecord]

        var duration: Double { endedAt.timeIntervalSince(startedAt) }
        var combinedText: String {
            recordings
                .flatMap { $0.paragraphs.map(\.text) }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var hasAnyText: Bool { !combinedText.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lifelog").font(.title2).bold()
                    Text("Recordings synced from your Pendant.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await triggerSync() }
                } label: {
                    if isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(isSyncing)
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)

            if pendantSync.isLiveRecording {
                liveBanner
                    .padding(.horizontal, 24)
            }

            if pendantRecords.isEmpty && !pendantSync.isLiveRecording {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(groupedByDay, id: \.0) { day, encs in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                                    .font(.headline)
                                    .foregroundStyle(.purple)
                                ForEach(encs) { enc in
                                    encounterRow(enc)
                                }
                            }
                            .padding(.horizontal, 24)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
    }

    private func encounterRow(_ enc: Encounter) -> some View {
        let isExpanded = expandedEncounters.contains(enc.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(enc.startedAt.formatted(.dateTime.hour().minute()))
                            .font(.body).bold()
                        if enc.recordings.count > 1 {
                            Text("→ \(enc.endedAt.formatted(.dateTime.hour().minute()))")
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                        Text("·").foregroundStyle(.tertiary)
                        Text(formatDuration(enc.duration))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(enc.recordings.count) clip\(enc.recordings.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if enc.hasAnyText {
                        Text(enc.combinedText)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(isExpanded ? nil : 2)
                    } else {
                        Text("(no transcribed text — open a clip to listen)")
                            .font(.caption)
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if enc.recordings.count > 1 {
                    Button {
                        if isExpanded { expandedEncounters.remove(enc.id) }
                        else { expandedEncounters.insert(enc.id) }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.borderless)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(enc.recordings) { rec in
                        Button {
                            appState.selectedView = .detail(rec.id)
                        } label: {
                            HStack {
                                Image(systemName: "play.circle")
                                    .foregroundStyle(.secondary)
                                Text(rec.createdAt.formatted(.dateTime.hour().minute().second()))
                                    .font(.caption.monospaced())
                                Text("·").foregroundStyle(.tertiary)
                                Text(formatDuration(rec.duration))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let firstLine = rec.paragraphs.first?.text {
                                    Text(firstLine).font(.caption).lineLimit(1)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 8)
                .padding(.top, 4)
            }
        }
        .padding(12)
        .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            // Single recording → open Detail directly. Multi-clip → toggle expand.
            if enc.recordings.count == 1, let only = enc.recordings.first {
                appState.selectedView = .detail(only.id)
            } else {
                if isExpanded { expandedEncounters.remove(enc.id) }
                else { expandedEncounters.insert(enc.id) }
            }
        }
    }

    private var liveBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text("Pendant recording in progress").font(.headline)
                Spacer()
                Text(formatDuration(pendantSync.liveDurationSec))
                    .font(.title3.monospacedDigit())
            }
            if !pendantSync.liveParagraphs.isEmpty || !pendantSync.liveInterim.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(pendantSync.liveParagraphs) { p in
                            Text(p.text).textSelection(.enabled)
                        }
                        if !pendantSync.liveInterim.isEmpty {
                            Text(pendantSync.liveInterim)
                                .italic()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(14)
        .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "circle.dotted.circle")
                .font(.system(size: 64))
                .foregroundStyle(.purple.opacity(0.7))
            Text("No pendant recordings yet").font(.headline)
            Text("Your XooMe Pendant captures audio to its onboard storage. When it comes in Bluetooth range, recordings sync here automatically.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            Text("Pendant integration is in development — once Stage 2 of the BLE protocol lands, this view will populate live.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lifelogRow(_ rec: TranscriptRecord) -> some View {
        Button {
            appState.selectedView = .detail(rec.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                statusIndicator(for: rec.pendantSyncStatus ?? .synced)

                VStack(alignment: .leading, spacing: 4) {
                    Text(rec.title.isEmpty
                         ? rec.createdAt.formatted(.dateTime.hour().minute())
                         : rec.title)
                        .font(.body).bold()
                    HStack(spacing: 8) {
                        Text(rec.createdAt.formatted(.dateTime.hour().minute()))
                        Text("·")
                        Text(formatDuration(rec.duration))
                        if rec.summaryMarkdown != nil {
                            Text("·").foregroundStyle(.tertiary)
                            Text("summary").foregroundStyle(.green)
                        }
                        if rec.actionItems != nil {
                            Text("·").foregroundStyle(.tertiary)
                            Text("actions").foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func statusIndicator(for status: PendantSyncStatus) -> some View {
        switch status {
        case .synced:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .pending:
            Image(systemName: "circle.dashed")
                .foregroundStyle(.yellow)
        case .downloaded:
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.blue)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private func triggerSync() async {
        isSyncing = true
        pendantSync.triggerSync()
        await Task.sleep_ms(800)
        appState.reloadList()
        isSyncing = false
    }
}

private extension Task where Success == Never, Failure == Never {
    static func sleep_ms(_ ms: UInt64) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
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
