import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreAudio

/// Captures system audio via ScreenCaptureKit (macOS 13+) and optionally
/// the microphone via AVAudioEngine, downsamples both to 16 kHz mono PCM,
/// mixes them, and emits Int16 buffers ready for streaming to Deepgram.
@MainActor
final class AudioCapture: NSObject, SCStreamDelegate, SCStreamOutput {
    // Public output stream (16 kHz mono Int16 chunks).
    var onPCM: ((Data) -> Void)?
    var onLevels: ((_ system: Float, _ mic: Float) -> Void)?
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    private var systemAudioFormat: AVAudioFormat?

    // Mic side
    private let micEngine = AVAudioEngine()
    private var micActive = false

    // Mix buffers (small ring buffers feeding the converter on a serial queue).
    private let mixQueue = DispatchQueue(label: "xoome.mix")
    private var pendingSystem: [Float] = []
    private var pendingMic: [Float] = []
    private let targetRate: Double = 16_000

    // System gain / mic gain (0...1.5).
    var systemGain: Float = 1.0
    var micGain: Float = 1.0

    // Output file writer (records the mixed stream to .m4a alongside live transcription).
    private var fileWriter: AVAssetWriter?
    private var fileWriterInput: AVAssetWriterInput?
    private var fileURL: URL?

    enum Mode {
        case systemOnly
        case mixed(micUID: String?)
        /// Capture audio from one specific app via SCContentFilter's
        /// includingApplications: filter. `bundleId` matches a running
        /// SCRunningApplication. `micUID` mixes a mic input on top.
        case applicationFiltered(bundleId: String, micUID: String?)
    }

    func start(mode: Mode, recordToFile: URL?) async throws {
        // 1. ScreenCaptureKit content discovery
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw NSError(domain: "XooMe", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display available for capture"])
        }

        let filter: SCContentFilter
        switch mode {
        case .applicationFiltered(let bundleId, _):
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleId }) else {
                throw NSError(domain: "XooMe", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Application '\(bundleId)' not running or not capturable. Open it and try again."
                ])
            }
            // Capture audio only from this app — system + other apps are silent.
            filter = SCContentFilter(display: display,
                                     including: [app],
                                     exceptingWindows: [])
        case .systemOnly, .mixed:
            // Capture audio from all on-screen apps (we ignore video).
            let excluded: [SCRunningApplication] = []
            let excludedWindows: [SCWindow] = []
            filter = SCContentFilter(display: display,
                                     excludingApplications: excluded,
                                     exceptingWindows: excludedWindows)
        }

        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        // We don't actually want video, but SCStream requires a video output.
        // Set tiny dimensions and discard frames in didOutputSampleBuffer.
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)  // 1 fps
        cfg.queueDepth = 5
        cfg.showsCursor = false

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: mixQueue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: mixQueue)
        self.stream = stream

        // 2. Mic side (if requested)
        switch mode {
        case .mixed(let micUID):
            try setupMic(uid: micUID)
        case .applicationFiltered(_, let micUID):
            if let micUID, !micUID.isEmpty {
                try setupMic(uid: micUID)
            }
        case .systemOnly:
            break
        }

        // 3. File writer
        if let url = recordToFile {
            try setupFileWriter(url: url)
        }

        // 4. Start everything
        try await stream.startCapture()
        if micActive {
            try micEngine.start()
        }
        fileWriter?.startWriting()
        fileWriter?.startSession(atSourceTime: .zero)
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil

        if micActive {
            micEngine.stop()
            micEngine.inputNode.removeTap(onBus: 0)
            micActive = false
        }

        if let input = fileWriterInput {
            input.markAsFinished()
        }
        if let writer = fileWriter {
            await withCheckedContinuation { cont in
                writer.finishWriting { cont.resume() }
            }
        }
        fileWriter = nil
        fileWriterInput = nil
    }

    func setSystemGain(_ value: Float) { systemGain = max(0, min(1.5, value)) }
    func setMicGain(_ value: Float) { micGain = max(0, min(1.5, value)) }

    // MARK: - Mic setup

    private func setupMic(uid: String?) throws {
        // Optional: select a specific input device by UID via Core Audio.
        if let uid, !uid.isEmpty {
            try setDefaultInputDevice(uid: uid)
        }
        let input = micEngine.inputNode
        let inFmt = input.outputFormat(forBus: 0)

        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { [weak self] buffer, _ in
            guard let self else { return }
            self.handleMicBuffer(buffer)
        }
        micActive = true
    }

    private func setDefaultInputDevice(uid: String) throws {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)

        for id in ids {
            if let did = deviceUID(id), did == uid {
                var deviceID = id
                var setAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultInputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                let propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
                AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                           &setAddr, 0, nil, propSize, &deviceID)
                return
            }
        }
    }

    // MARK: - File writer

    private func setupFileWriter(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        if writer.canAdd(input) { writer.add(input) }
        fileWriter = writer
        fileWriterInput = input
        fileURL = url
    }

    // MARK: - SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.onError?(error) }
    }

    // MARK: - SCStreamOutput

    nonisolated func stream(_ stream: SCStream,
                            didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        guard let pcm = sampleBuffer.toFloatPlanar() else { return }
        // pcm is interleaved Float32 stereo at 48 kHz; downmix + downsample.
        let mono = downmixStereoToMono(pcm.samples, channels: pcm.channels)
        let resampled = resampleLinear(mono, from: Double(pcm.sampleRate), to: 16_000)
        Task { @MainActor [weak self] in
            self?.handleSystemSamples(resampled)
        }
    }

    // MARK: - Mixing

    private func handleSystemSamples(_ samples: [Float]) {
        // Apply gain
        let g = systemGain
        let scaled = samples.map { $0 * g }
        // Compute peak for level meter
        let peak = scaled.max(by: { abs($0) < abs($1) }).map { abs($0) } ?? 0
        pendingSystem.append(contentsOf: scaled)
        emitLevels(systemPeak: peak, micPeak: nil)
        flushIfReady()
    }

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let ptr = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        var samples = [Float](repeating: 0, count: frames)
        memcpy(&samples, ptr, frames * MemoryLayout<Float>.size)

        let inRate = buffer.format.sampleRate
        let resampled = resampleLinear(samples, from: inRate, to: 16_000)
        let g = micGain
        let scaled = resampled.map { $0 * g }
        let peak = scaled.max(by: { abs($0) < abs($1) }).map { abs($0) } ?? 0

        Task { @MainActor [weak self] in
            self?.pendingMic.append(contentsOf: scaled)
            self?.emitLevels(systemPeak: nil, micPeak: peak)
            self?.flushIfReady()
        }
    }

    private func flushIfReady() {
        // Emit chunks of 1600 samples (100 ms at 16 kHz).
        let chunkSize = 1600
        while min(pendingSystem.count, micActive ? pendingMic.count : .max) >= chunkSize {
            let sys = Array(pendingSystem.prefix(chunkSize))
            pendingSystem.removeFirst(chunkSize)

            var mixed = sys
            if micActive {
                let mic = Array(pendingMic.prefix(chunkSize))
                pendingMic.removeFirst(chunkSize)
                for i in 0..<chunkSize {
                    mixed[i] = clip(mixed[i] + mic[i])
                }
            }
            emitInt16Chunk(mixed)
        }

        // If mic is active but its buffer is way ahead of system, drop excess
        // to prevent unbounded memory growth.
        if micActive && pendingMic.count > 16_000 {
            pendingMic.removeFirst(pendingMic.count - 16_000)
        }
        if pendingSystem.count > 16_000 {
            pendingSystem.removeFirst(pendingSystem.count - 16_000)
        }
    }

    private func emitInt16Chunk(_ floats: [Float]) {
        var int16 = [Int16](repeating: 0, count: floats.count)
        for i in 0..<floats.count {
            let v = max(-1, min(1, floats[i]))
            int16[i] = Int16(v * 32767)
        }
        let data = int16.withUnsafeBufferPointer { Data(buffer: $0) }
        onPCM?(data)
        appendToFile(int16: int16)
    }

    private func appendToFile(int16: [Int16]) {
        guard let input = fileWriterInput, input.isReadyForMoreMediaData,
              let writer = fileWriter, writer.status == .writing
        else { return }
        // Wrap as PCM 16-bit @ 16 kHz mono in a CMSampleBuffer
        let frameCount = int16.count
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        guard let format else { return }

        var blockBuf: CMBlockBuffer?
        let byteCount = frameCount * 2
        let bytesPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount,
                                                        alignment: MemoryLayout<Int16>.alignment)
        int16.withUnsafeBufferPointer { src in
            bytesPtr.copyMemory(from: src.baseAddress!, byteCount: byteCount)
        }
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: bytesPtr, blockLength: byteCount,
            blockAllocator: kCFAllocatorMalloc, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0,
            blockBufferOut: &blockBuf)
        guard let blockBuf else { return }

        let now = CMTime(value: CMTimeValue(_currentSampleTime), timescale: 16_000)
        _currentSampleTime += Int64(frameCount)
        var sampleBuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: CMTimeValue(frameCount), timescale: 16_000),
                                        presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sampleSize = 2
        CMSampleBufferCreate(allocator: nil, dataBuffer: blockBuf, dataReady: true,
                             makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format,
                             sampleCount: frameCount, sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                             sampleBufferOut: &sampleBuf)
        if let sampleBuf {
            input.append(sampleBuf)
        }
    }

    private var _currentSampleTime: Int64 = 0

    private var lastLevelEmit: Date = .distantPast
    private var pendingSystemPeak: Float = 0
    private var pendingMicPeak: Float = 0
    private func emitLevels(systemPeak: Float?, micPeak: Float?) {
        if let s = systemPeak { pendingSystemPeak = max(pendingSystemPeak, s) }
        if let m = micPeak { pendingMicPeak = max(pendingMicPeak, m) }
        let now = Date()
        if now.timeIntervalSince(lastLevelEmit) > 0.05 {
            onLevels?(pendingSystemPeak, pendingMicPeak)
            pendingSystemPeak = 0
            pendingMicPeak = 0
            lastLevelEmit = now
        }
    }

    private func clip(_ x: Float) -> Float { max(-1, min(1, x)) }
}

// MARK: - Helpers

private func downmixStereoToMono(_ samples: [Float], channels: Int) -> [Float] {
    if channels == 1 { return samples }
    var out = [Float](repeating: 0, count: samples.count / channels)
    for i in 0..<out.count {
        var s: Float = 0
        for c in 0..<channels { s += samples[i * channels + c] }
        out[i] = s / Float(channels)
    }
    return out
}

private func resampleLinear(_ input: [Float], from: Double, to: Double) -> [Float] {
    if abs(from - to) < 0.5 { return input }
    let ratio = from / to
    let outCount = Int(Double(input.count) / ratio)
    var out = [Float](repeating: 0, count: outCount)
    for i in 0..<outCount {
        let pos = Double(i) * ratio
        let idx = Int(pos)
        let frac = Float(pos - Double(idx))
        if idx + 1 < input.count {
            out[i] = input[idx] * (1 - frac) + input[idx + 1] * frac
        } else if idx < input.count {
            out[i] = input[idx]
        }
    }
    return out
}

private extension CMSampleBuffer {
    /// Decode an audio sample buffer into interleaved Float32 with sample rate + channel count.
    func toFloatPlanar() -> (samples: [Float], sampleRate: Int, channels: Int)? {
        guard let format = CMSampleBufferGetFormatDescription(self),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { return nil }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(self)
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bitDepth = Int(asbd.mBitsPerChannel)

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            self, bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(&audioBufferList)
        guard let first = buffers.first, let dataPtr = first.mData else { return nil }

        let byteCount = Int(first.mDataByteSize)
        var floats = [Float](repeating: 0, count: frames * channels)

        if isFloat && bitDepth == 32 {
            // Already Float32 interleaved
            let count = byteCount / MemoryLayout<Float>.size
            let p = dataPtr.bindMemory(to: Float.self, capacity: count)
            for i in 0..<min(count, floats.count) { floats[i] = p[i] }
        } else if !isFloat && bitDepth == 16 {
            let count = byteCount / MemoryLayout<Int16>.size
            let p = dataPtr.bindMemory(to: Int16.self, capacity: count)
            for i in 0..<min(count, floats.count) {
                floats[i] = Float(p[i]) / 32768
            }
        } else {
            return nil
        }
        return (floats, Int(asbd.mSampleRate), channels)
    }
}

// MARK: - Device enumeration (Core Audio)

enum AudioDevices {
    static func listInputs() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)

        let defaultID = currentDefaultInput()
        var out: [AudioInputDevice] = []
        for id in ids {
            guard hasInputStream(id) else { continue }
            let name = deviceName(id) ?? "Audio device"
            let uid = deviceUID(id) ?? "\(id)"
            out.append(AudioInputDevice(id: uid, name: name, isDefault: id == defaultID))
        }
        return out
    }

    private static func currentDefaultInput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func hasInputStream(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let buf = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(size))
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buf) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(buf)
        var channels: UInt32 = 0
        for b in list { channels += b.mNumberChannels }
        return channels > 0
    }
}

private func deviceName(_ id: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr,
          let n = name?.takeRetainedValue() else { return nil }
    return n as String
}

private func deviceUID(_ id: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &uid) == noErr,
          let u = uid?.takeRetainedValue() else { return nil }
    return u as String
}
