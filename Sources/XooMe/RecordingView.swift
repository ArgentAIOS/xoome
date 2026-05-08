import SwiftUI
import AppKit
import CoreGraphics

@MainActor
final class RecordingController: ObservableObject {
    @Published var isRecording = false
    @Published var liveParagraphs: [Paragraph] = []
    @Published var interim = ""
    @Published var systemLevel: Float = 0
    @Published var micLevel: Float = 0
    @Published var statusMessage: String = ""
    @Published var elapsed: TimeInterval = 0

    @Published var inputDevices: [AudioInputDevice] = []
    @Published var selectedMicUID: String?
    @Published var includeMic: Bool = true
    @Published var systemGain: Float = 1.0
    @Published var micGain: Float = 1.0

    /// Picker model: what the system-audio channel captures.
    enum SystemChoice: Hashable {
        case wholeSystem
        case application(bundleId: String, name: String)
    }
    @Published var systemChoice: SystemChoice = .wholeSystem
    @Published var availableApps: [RunningApp] = []

    private var capture: AudioCapture?
    private var stream: DeepgramStream?
    private var startedAt: Date?
    private var timerTask: Task<Void, Never>?
    private var recordingURL: URL?

    func refreshDevices() {
        inputDevices = AudioDevices.listInputs()
        if selectedMicUID == nil {
            selectedMicUID = inputDevices.first(where: \.isDefault)?.id ?? inputDevices.first?.id
        }
    }

    func refreshApps() async {
        let apps = await AppSources.list()
        await MainActor.run { self.availableApps = apps }
    }

    var systemChoiceLabel: String {
        switch systemChoice {
        case .wholeSystem: return "Whole system audio"
        case .application(_, let name): return name
        }
    }

    func start(apiKey: String) async {
        guard !apiKey.isEmpty else {
            statusMessage = "No Deepgram API key. Open Settings."
            return
        }

        // Pre-flight: ScreenCaptureKit needs Screen Recording permission. macOS
        // treats different bundle IDs as different apps, so a recent reinstall
        // or rename revokes access — which manifests as "mic captures, system
        // audio is silent". Catch this up-front instead of producing a broken
        // recording.
        if !CGPreflightScreenCaptureAccess() {
            statusMessage = "Screen Recording permission needed for system audio. Open System Settings → Privacy & Security → Screen Recording, enable XooMe, then quit and relaunch."
            _ = CGRequestScreenCaptureAccess()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            return
        }

        liveParagraphs = []
        interim = ""
        systemLevel = 0
        micLevel = 0
        statusMessage = "Requesting permissions…"

        let recID = UUID()
        let outURL = Storage.recordingsDir.appendingPathComponent("\(recID.uuidString).m4a")
        recordingURL = outURL

        let cap = AudioCapture()
        cap.setSystemGain(systemGain)
        cap.setMicGain(micGain)
        cap.onLevels = { [weak self] sys, mic in
            Task { @MainActor in
                self?.systemLevel = sys
                self?.micLevel = mic
            }
        }
        cap.onError = { [weak self] err in
            Task { @MainActor in
                self?.statusMessage = "Capture error: \(err.localizedDescription)"
                await self?.stop(saveAs: nil)
            }
        }

        let dg = DeepgramStream()
        dg.onTranscript = { [weak self] paras, interim in
            Task { @MainActor in
                self?.liveParagraphs = paras
                self?.interim = interim
            }
        }
        dg.onError = { [weak self] err in
            Task { @MainActor in
                self?.statusMessage = "Deepgram: \(err.localizedDescription)"
            }
        }

        cap.onPCM = { [weak dg] data in
            dg?.send(data)
        }

        do {
            try dg.open(apiKey: apiKey)
            statusMessage = "Connected to Deepgram"

            let mode: AudioCapture.Mode
            switch systemChoice {
            case .wholeSystem:
                mode = includeMic
                    ? .mixed(micUID: selectedMicUID)
                    : .systemOnly
            case .application(let bundleId, _):
                mode = .applicationFiltered(
                    bundleId: bundleId,
                    micUID: includeMic ? selectedMicUID : nil
                )
            }
            try await cap.start(mode: mode, recordToFile: outURL)

            self.capture = cap
            self.stream = dg
            self.isRecording = true
            self.startedAt = Date()
            self.statusMessage = "Recording…"
            startTimer()
        } catch {
            statusMessage = "Could not start: \(error.localizedDescription)"
            await dg.close()
        }
    }

    func stop(saveAs title: String?) async {
        timerTask?.cancel()
        timerTask = nil
        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0

        if let cap = capture {
            await cap.stop()
        }
        capture = nil

        if let dg = stream {
            await dg.close()
        }
        let final = stream?.paragraphs ?? liveParagraphs
        stream = nil

        isRecording = false
        statusMessage = ""

        // Persist to history
        if !final.isEmpty {
            let id = recordingURL.flatMap { url -> UUID? in
                let stem = url.deletingPathExtension().lastPathComponent
                return UUID(uuidString: stem)
            } ?? UUID()
            let now = Date()
            let titleStr = title ?? "Recording \(now.formatted(date: .abbreviated, time: .shortened))"
            var rec = TranscriptRecord(
                id: id,
                title: titleStr,
                sourcePath: recordingURL?.path,
                audioPath: recordingURL?.path,
                audioMime: "audio/mp4",
                createdAt: now,
                duration: duration,
                diarized: true,
                paragraphs: final
            )
            rec = Storage.saveTranscript(rec)
            NotificationCenter.default.post(name: .transcriptSaved, object: rec.id)
        }
    }

    func setSystemGain(_ v: Float) {
        systemGain = v
        capture?.setSystemGain(v)
    }
    func setMicGain(_ v: Float) {
        micGain = v
        capture?.setMicGain(v)
    }

    private func startTimer() {
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { break }
                if let started = await MainActor.run(body: { self.startedAt }) {
                    await MainActor.run { self.elapsed = Date().timeIntervalSince(started) }
                }
            }
        }
    }
}

extension Notification.Name {
    static let transcriptSaved = Notification.Name("XooMe.transcriptSaved")
}

struct RecordingView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var controller = RecordingController()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("New recording").font(.title2).bold()
                Spacer()
                Button("← Back") { appState.selectedView = .transcripts }
                    .buttonStyle(.borderless)
            }

            sourceCard

            controlsBar

            if !controller.statusMessage.isEmpty {
                Text(controller.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !controller.liveParagraphs.isEmpty || !controller.interim.isEmpty {
                liveTranscriptCard
            }

            Spacer()
        }
        .padding(24)
        .onAppear {
            controller.refreshDevices()
            Task { await controller.refreshApps() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .transcriptSaved)) { note in
            appState.reloadList()
            if let id = note.object as? UUID {
                appState.selectedView = .detail(id)
            }
        }
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SYSTEM AUDIO SOURCE").font(.caption).foregroundStyle(.secondary)
                    sourcePickerMenu
                    Text(sourceHelpText)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                LevelBar(value: controller.systemLevel)
                    .frame(width: 220)
                    .padding(.top, 18)
            }
            HStack {
                Text("Volume").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { Double(controller.systemGain) },
                    set: { controller.setSystemGain(Float($0)) }
                ), in: 0...1.5)
                Text("\(Int(controller.systemGain * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }

            Divider().padding(.vertical, 4)

            Toggle("Also record my microphone", isOn: $controller.includeMic)
                .toggleStyle(.checkbox)

            if controller.includeMic {
                HStack {
                    Picker("Mic", selection: Binding(
                        get: { controller.selectedMicUID ?? "" },
                        set: { controller.selectedMicUID = $0.isEmpty ? nil : $0 }
                    )) {
                        ForEach(controller.inputDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    .frame(maxWidth: 360)
                    Spacer()
                    LevelBar(value: controller.micLevel)
                        .frame(width: 220)
                }
                HStack {
                    Text("Volume").font(.caption).foregroundStyle(.secondary)
                    Slider(value: Binding(
                        get: { Double(controller.micGain) },
                        set: { controller.setMicGain(Float($0)) }
                    ), in: 0...1.5)
                    Text("\(Int(controller.micGain * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .padding(16)
        .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var sourcePickerMenu: some View {
        Menu {
            Button {
                controller.systemChoice = .wholeSystem
            } label: {
                Label("Whole system audio", systemImage: "speaker.wave.3.fill")
            }
            if !controller.availableApps.isEmpty {
                Section("Running Applications") {
                    ForEach(controller.availableApps) { app in
                        Button {
                            controller.systemChoice = .application(
                                bundleId: app.bundleIdentifier,
                                name: app.displayName)
                        } label: {
                            if let icon = app.icon {
                                Label {
                                    Text(app.displayName)
                                } icon: {
                                    Image(nsImage: icon)
                                }
                            } else {
                                Label(app.displayName, systemImage: "app")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if case .application(_, let name) = controller.systemChoice,
                   let app = controller.availableApps.first(where: { $0.displayName == name }),
                   let icon = app.icon {
                    Image(nsImage: icon)
                        .resizable().frame(width: 16, height: 16)
                } else {
                    Image(systemName: "speaker.wave.3.fill")
                        .foregroundStyle(.secondary)
                }
                Text(controller.systemChoiceLabel)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
            .frame(width: 320, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var sourceHelpText: String {
        switch controller.systemChoice {
        case .wholeSystem:
            return "Captured natively via ScreenCaptureKit (no BlackHole needed)."
        case .application:
            return "Captures audio only from this app — silent for everything else."
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            if controller.isRecording {
                Button {
                    Task { await controller.stop(saveAs: nil) }
                } label: {
                    Label("Stop", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                Text(formatTime(controller.elapsed))
                    .font(.title3.monospacedDigit())
            } else {
                Button {
                    Task { await controller.start(apiKey: appState.config.deepgramApiKey) }
                } label: {
                    Label("Start recording", systemImage: "record.circle.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var liveTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("LIVE TRANSCRIPT").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let multi = Set(controller.liveParagraphs.map(\.speaker)).count > 1
                    ForEach(controller.liveParagraphs) { p in
                        VStack(alignment: .leading, spacing: 2) {
                            if multi {
                                Text("Speaker \(p.speaker)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(p.text)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                    }
                    if !controller.interim.isEmpty {
                        Text(controller.interim)
                            .font(.body)
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            .frame(maxHeight: 320)
        }
    }
}

struct LevelBar: View {
    var value: Float
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.gray.opacity(0.2))
                RoundedRectangle(cornerRadius: 4)
                    .fill(LinearGradient(colors: [.green, .yellow, .red],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(2, CGFloat(min(1, value)) * geo.size.width))
                    .animation(.linear(duration: 0.06), value: value)
            }
        }
        .frame(height: 6)
    }
}

private func formatTime(_ t: TimeInterval) -> String {
    let s = Int(t)
    let m = s / 60
    let ss = s % 60
    return String(format: "%d:%02d", m, ss)
}
