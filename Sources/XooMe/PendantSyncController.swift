import Foundation
import AVFoundation
import CoreBluetooth
import Combine
import os.log

private let scLog = Logger(subsystem: "com.jasonbrashear.xoome", category: "sync")

/// Coordinates the pendant's BLE session beyond the bond:
///
/// 1. After PendantClient signals `onSessionReady` (TimeSync sent), write
///    `EnableDataStream(realTime=1)` so the pendant streams audio over RX.
/// 2. Receive reassembled application payloads, parse as real-time messages.
/// 3. On `recording_start`, open a fresh `DeepgramStream`. Decode incoming
///    Opus frames into Float32 PCM and forward as Int16 chunks to Deepgram.
/// 4. On `recording_stop`, close the Deepgram stream, snapshot final
///    paragraphs, and persist a `TranscriptRecord` with `source: .pendant`.
/// 5. Periodically write `Ack(upToIndex)` so the pendant frees flash pages.
@MainActor
final class PendantSyncController: NSObject, ObservableObject {
    @Published var isLiveRecording: Bool = false
    @Published var liveParagraphs: [Paragraph] = []
    @Published var liveInterim: String = ""
    @Published var liveStartedAt: Date? = nil
    @Published var liveDurationSec: Double = 0
    @Published var lastError: String? = nil

    private let pendant: PendantClient
    private weak var appState: AppState?
    private let opusDecoder: OpusDecoder?

    private var dgStream: DeepgramStream? = nil
    private var sessionStartedAt: Date? = nil
    private var pcmAccumulator: [Int16] = []  // for the m4a sidecar file
    private var fileWriter: PendantFileWriter? = nil
    private var lastRxIndex: UInt64 = 0
    private var lastAckedIndex: UInt64 = 0
    private var ackTask: Task<Void, Never>? = nil
    private var durationTimer: Task<Void, Never>? = nil
    private var lastOpusAt: Date? = nil
    private var sessionTimeoutTask: Task<Void, Never>? = nil
    private var totalOpusFrames: Int = 0
    private var loggedFirstFrameForSession: Bool = false

    init(pendant: PendantClient, appState: AppState) {
        self.pendant = pendant
        self.appState = appState
        // Opus decoder may fail to construct on older macOS; we fall back to
        // raw-Opus storage in that case (still useful for later replay).
        self.opusDecoder = try? OpusDecoder()
        super.init()

        pendant.onSessionReady = { [weak self] _, _ in
            guard let self else { return }
            // Always probe device status — cheap, gives us a known response.
            let status = PendantWire.encodeGetDeviceStatus()
            scLog.info("→ GetDeviceStatus \(status.count, privacy: .public)B")
            self.pendant.writeTX(status)
            // Real-time streaming is opt-in. By default the pendant just
            // waits, the user clicks Sync now to drain NAND when ready.
            if self.appState?.config.pendantAutoStreamRealtime == true {
                let cmd = PendantWire.encodeDownloadFlashPages(batchMode: false, realTime: true)
                scLog.info("→ EnableDataStream(realTime=1) \(cmd.count, privacy: .public)B")
                self.pendant.writeTX(cmd)
            }
        }

        pendant.onRxPayload = { [weak self] payload in
            let hex = payload.map { String(format: "%02x", $0) }.joined()
            scLog.info("RX \(payload.count, privacy: .public)B hex=\(hex, privacy: .public)")
            self?.handleRxPayload(payload)
        }
    }

    // MARK: - RX dispatch

    private func handleRxPayload(_ payload: Data) {
        // Storage-mode strict path first (mirrors Omi's reference). Falls back
        // to the signature-based walker for real-time mode where the
        // wrapping is shallower.
        let storageFrames = PendantWire.extractOpusFromStorage(payload)
        let mode: String
        let opusFrames: [Data]
        if !storageFrames.isEmpty {
            opusFrames = storageFrames
            mode = "storage"
        } else {
            opusFrames = PendantWire.extractOpusFrames(payload)
            mode = "realtime"
        }
        let pageIndex = PendantWire.extractMaxPageIndex(payload)
        let flags = PendantWire.extractRecordingFlags(payload)

        scLog.info("parsed[\(mode, privacy: .public)]: opus=\(opusFrames.count, privacy: .public) page_idx=\(pageIndex ?? 0, privacy: .public) start=\(flags.didStartRecording, privacy: .public) stop=\(flags.didStopRecording, privacy: .public)")

        // First-frame hex dump per session — drop into Grok / a GitHub issue
        // for byte-level diff against Omi's expected output.
        if !opusFrames.isEmpty, !loggedFirstFrameForSession {
            let head = opusFrames[0].prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            scLog.info("first frame[\(mode, privacy: .public)] (\(opusFrames[0].count, privacy: .public) B): \(head, privacy: .public)")
            loggedFirstFrameForSession = true
        }

        // Firmware-driven boundaries take priority over the silence timeout.
        // did_start_recording: pendant just transitioned to RECORDING state.
        //   If we already had an open session (e.g., from a previous chunk),
        //   close it first so the new one is its own record.
        if flags.didStartRecording {
            if isLiveRecording {
                Task { await self.stopSession() }
            }
        }

        if let p = pageIndex, p > lastRxIndex {
            lastRxIndex = p
            scheduleAckIfNeeded()
        }

        if !opusFrames.isEmpty {
            if !isLiveRecording {
                startSession()
            }
            lastOpusAt = Date()
            totalOpusFrames += opusFrames.count

            var totalSamples = 0
            var decodeErrors = 0
            var tocCounts: [UInt8: Int] = [:]
            for frame in opusFrames {
                if let toc = frame.first {
                    tocCounts[toc, default: 0] += 1
                }
                guard let decoder = opusDecoder else { continue }
                do {
                    let samples = try decoder.decode(frame)
                    totalSamples += samples.count
                    if samples.isEmpty { continue }
                    let int16 = samples.map { f -> Int16 in
                        let v = max(-1, min(1, f))
                        return Int16(v * 32767)
                    }
                    let data = int16.withUnsafeBufferPointer { Data(buffer: $0) }
                    dgStream?.send(data)
                    fileWriter?.append(int16)
                    pcmAccumulator.append(contentsOf: int16)
                } catch {
                    decodeErrors += 1
                    lastError = "opus decode: \(error.localizedDescription)"
                }
            }
            let tocSummary = tocCounts.sorted { $0.key < $1.key }
                .map { String(format: "0x%02x×%d", $0.key, $0.value) }
                .joined(separator: " ")
            scLog.info("decoded \(opusFrames.count, privacy: .public) frames → \(totalSamples, privacy: .public) samples (errors=\(decodeErrors, privacy: .public)) tocs=\(tocSummary, privacy: .public)")
            // Reset the silence-timeout that closes a session.
            scheduleSessionTimeout()
        }

        // did_stop_recording is the authoritative signal — close immediately.
        if flags.didStopRecording, isLiveRecording {
            Task { await self.stopSession() }
        }
    }

    /// Manually trigger a sync drain — wired to the "Sync now" button.
    /// If the pendant is disconnected, kicks off a fresh scan; the
    /// existing onSessionReady handler will then send the right commands
    /// once chars are discovered. If already connected, sends batch-mode
    /// commands directly to flush stored pages.
    func triggerSync() {
        scLog.info("triggerSync() — ready=\(self.pendant.isReady, privacy: .public) state=\(self.pendant.state.rawValue, privacy: .public)")
        guard pendant.isReady else {
            scLog.info("not connected — triggering rescan")
            pendant.startScan()
            return
        }
        pendant.writeTX(PendantWire.encodeGetDeviceStatus())
        pendant.writeTX(PendantWire.encodeDownloadFlashPages(batchMode: true, realTime: false))
    }

    // MARK: - Session lifecycle

    private func startSession() {
        let now = Date()
        sessionStartedAt = now
        isLiveRecording = true
        liveParagraphs = []
        liveInterim = ""
        liveStartedAt = now
        liveDurationSec = 0
        pcmAccumulator = []
        loggedFirstFrameForSession = false  // re-enable hex dump for new session

        // Spin up file writer and Deepgram stream.
        let id = UUID()
        let outURL = Storage.recordingsDir.appendingPathComponent("\(id.uuidString).m4a")
        do {
            fileWriter = try PendantFileWriter(url: outURL)
        } catch {
            lastError = "file writer: \(error.localizedDescription)"
            fileWriter = nil
        }
        _pendingRecordingURL = outURL
        _pendingRecordingID = id

        let key = appState?.config.deepgramApiKey ?? ""
        guard !key.isEmpty else {
            lastError = "No Deepgram API key — pendant audio won't transcribe."
            return
        }
        let dg = DeepgramStream()
        dg.onTranscript = { [weak self] paras, interim in
            Task { @MainActor in
                self?.liveParagraphs = paras
                self?.liveInterim = interim
            }
        }
        dg.onError = { [weak self] err in
            Task { @MainActor in self?.lastError = "Deepgram: \(err.localizedDescription)" }
        }
        do {
            try dg.open(apiKey: key)
            self.dgStream = dg  // Assigned immediately so handleRxPayload's
                                // send calls hit a real stream, not a nil ref.
        } catch {
            self.lastError = "Deepgram open: \(error.localizedDescription)"
        }

        // Drive the duration timer.
        durationTimer?.cancel()
        durationTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { break }
                if let s = await MainActor.run(body: { self.sessionStartedAt }) {
                    await MainActor.run { self.liveDurationSec = Date().timeIntervalSince(s) }
                }
            }
        }
    }

    private var _pendingRecordingURL: URL?
    private var _pendingRecordingID: UUID?

    private func stopSession() async {
        durationTimer?.cancel()
        durationTimer = nil

        let final: [Paragraph]
        if let dg = dgStream {
            await dg.close()
            final = dg.paragraphs
            dgStream = nil
        } else {
            final = liveParagraphs
        }

        let writer = fileWriter
        fileWriter = nil
        await writer?.finish()

        let duration = sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let id = _pendingRecordingID ?? UUID()
        let url = _pendingRecordingURL
        _pendingRecordingID = nil
        _pendingRecordingURL = nil

        let titleStr = "Pendant recording — \(Date().formatted(date: .abbreviated, time: .shortened))"
        let rec = TranscriptRecord(
            id: id,
            title: titleStr,
            sourcePath: url?.path,
            audioPath: url?.path,
            audioMime: "audio/mp4",
            createdAt: sessionStartedAt ?? Date(),
            duration: duration,
            diarized: true,
            paragraphs: final,
            source: .pendant,
            pendantSyncedAt: Date(),
            pendantSyncStatus: .synced
        )
        _ = Storage.saveTranscript(rec)
        await MainActor.run {
            appState?.reloadList()
            isLiveRecording = false
            liveStartedAt = nil
            sessionStartedAt = nil
        }

        // Acknowledge through the highest known index now that audio is on disk.
        if lastRxIndex > lastAckedIndex {
            pendant.writeTX(PendantWire.encodeAck(upToIndex: Int(lastRxIndex)))
            lastAckedIndex = lastRxIndex
        }
    }

    // MARK: - Ack throttling

    private func scheduleAckIfNeeded() {
        // Ack every ~5s to keep NAND headroom up. Coalesces multiple
        // page-index updates between firings into a single ACK.
        guard ackTask == nil else { return }
        ackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await MainActor.run {
                guard let self else { return }
                if self.lastRxIndex > self.lastAckedIndex {
                    let ack = PendantWire.encodeAck(upToIndex: Int(self.lastRxIndex))
                    scLog.info("→ Ack(upTo=\(self.lastRxIndex, privacy: .public)) \(ack.count, privacy: .public)B")
                    self.pendant.writeTX(ack)
                    self.lastAckedIndex = self.lastRxIndex
                }
                self.ackTask = nil
            }
        }
    }

    // MARK: - Session timeout (silence ⇒ stop, fallback only)

    /// Fallback session-close — fires after 30 s of no Opus frames, in case
    /// the firmware-level did_stop_recording flag never arrives (e.g. user
    /// left BLE range mid-recording, or the page that carried the flag was
    /// dropped). Generous because batch-mode dumps can have legitimate
    /// multi-second BLE delivery gaps that aren't real silence.
    private static let silenceTimeoutSec: TimeInterval = 30

    private func scheduleSessionTimeout() {
        sessionTimeoutTask?.cancel()
        sessionTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.silenceTimeoutSec * 1_000_000_000))
            guard let self else { return }
            await MainActor.run {
                guard self.isLiveRecording else { return }
                if let last = self.lastOpusAt,
                   Date().timeIntervalSince(last) >= Self.silenceTimeoutSec - 0.5 {
                    Task { await self.stopSession() }
                }
            }
        }
    }
}

/// Writes incoming 16 kHz mono Int16 PCM to a .m4a file via AVAssetWriter.
@MainActor
final class PendantFileWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var sampleTime: Int64 = 0

    init(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        if writer.canAdd(input) { writer.add(input) }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ samples: [Int16]) {
        guard input.isReadyForMoreMediaData, writer.status == .writing else { return }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0,
                                       layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        guard let format else { return }

        let byteCount = samples.count * 2
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: byteCount,
                                                     alignment: MemoryLayout<Int16>.alignment)
        samples.withUnsafeBufferPointer { src in
            bytes.copyMemory(from: src.baseAddress!, byteCount: byteCount)
        }
        var blockBuf: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: bytes, blockLength: byteCount,
            blockAllocator: kCFAllocatorMalloc, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0,
            blockBufferOut: &blockBuf)
        guard let blockBuf else { return }

        let pts = CMTime(value: CMTimeValue(sampleTime), timescale: 16_000)
        sampleTime += Int64(samples.count)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(samples.count), timescale: 16_000),
            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = 2
        var sampleBuf: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: blockBuf, dataReady: true,
                             makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format,
                             sampleCount: samples.count, sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                             sampleBufferOut: &sampleBuf)
        if let sampleBuf {
            input.append(sampleBuf)
        }
    }

    func finish() async {
        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
    }
}
