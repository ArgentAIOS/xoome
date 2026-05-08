import Foundation

/// Hand-rolled protobuf encoder for the Limitless Pendant wire format.
/// We avoid `swift-protobuf` because the schema is small and stable, and
/// pulling in the full library + descriptor sets would dwarf this file.
///
/// Structure of every BLE TX write:
///
/// ```
/// BLE outer wrapper (protobuf)
///   1: index      varint   logical packet number (0 for single-shot)
///   2: seq        varint   fragment seq within the packet (0)
///   3: num_frags  varint   total fragments (1 for single-shot)
///   4: payload    bytes    application-level message
///
/// Application message (also protobuf, the field tag identifies the type)
///   6: SetCurrentTime { 1: ms_since_epoch (varint) }
///   7: Ack { 1: up_to_index (varint) }
///   8: DownloadFlashPages { 1: batch_mode (varint), 2: real_time (varint) }
///  21: GetDeviceStatus { } (empty body)
///  26: SetLedBrightness { 1: brightness 0..100 (varint) }
/// ```
///
/// References:
///   - BasedHardware/omi `app/lib/services/devices/limitless_connection.dart`
///   - `desktop/Desktop/Sources/Bluetooth/Connections/LimitlessDeviceConnection.swift`
///   - Sonnet's protocol handoff doc in the XooMe Obsidian vault.
enum PendantWire {

    // MARK: - Public encoders

    /// Send on every connect to align the pendant's RTC with wall-clock time.
    /// Also the recommended first write — triggers LE Secure Connections pairing
    /// because the TX characteristic requires encryption.
    static func encodeTimeSync(date: Date = Date()) -> Data {
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        var inner = Data()
        appendField(&inner, tag: 1, varint: UInt64(ms))
        return wrapBLE(applicationTag: 6, body: inner)
    }

    /// Frees NAND on the device up to and including `upToIndex`.
    static func encodeAck(upToIndex: Int) -> Data {
        var inner = Data()
        appendField(&inner, tag: 1, varint: UInt64(upToIndex))
        return wrapBLE(applicationTag: 7, body: inner)
    }

    /// Tag 8 with batch=1, realtime=0 → start downloading stored flash pages.
    /// Tag 8 with batch=0, realtime=1 → enable real-time audio stream.
    static func encodeDownloadFlashPages(batchMode: Bool, realTime: Bool) -> Data {
        var inner = Data()
        appendField(&inner, tag: 1, varint: batchMode ? 1 : 0)
        appendField(&inner, tag: 2, varint: realTime ? 1 : 0)
        return wrapBLE(applicationTag: 8, body: inner)
    }

    /// Empty body — replies on RX with oldest/newest flash-page indexes etc.
    static func encodeGetDeviceStatus() -> Data {
        return wrapBLE(applicationTag: 21, body: Data())
    }

    static func encodeSetLedBrightness(_ pct: UInt8) -> Data {
        var inner = Data()
        appendField(&inner, tag: 1, varint: UInt64(min(100, pct)))
        return wrapBLE(applicationTag: 26, body: inner)
    }

    // MARK: - Internals

    /// Wrap a single application message in the BLE outer envelope:
    ///   1: index = 0, 2: seq = 0, 3: num_frags = 1, 4: payload
    ///
    /// A real implementation would fragment messages > MTU, but our
    /// outbound control messages are all under 32 bytes — single fragment.
    private static func wrapBLE(applicationTag: Int, body: Data) -> Data {
        // Application envelope: { tag: <body> } as a length-delimited field.
        var appMsg = Data()
        appendLengthDelimited(&appMsg, tag: applicationTag, value: body)

        // BLE wrapper.
        var out = Data()
        appendField(&out, tag: 1, varint: 0)            // index
        appendField(&out, tag: 2, varint: 0)            // seq
        appendField(&out, tag: 3, varint: 1)            // num_frags
        appendLengthDelimited(&out, tag: 4, value: appMsg)
        return out
    }

    private static func appendField(_ data: inout Data, tag: Int, varint value: UInt64) {
        let key = UInt64(tag) << 3 | 0   // wire type 0 = varint
        appendVarint(&data, key)
        appendVarint(&data, value)
    }

    private static func appendLengthDelimited(_ data: inout Data, tag: Int, value: Data) {
        let key = UInt64(tag) << 3 | 2   // wire type 2 = length-delimited
        appendVarint(&data, key)
        appendVarint(&data, UInt64(value.count))
        data.append(value)
    }

    private static func appendVarint(_ data: inout Data, _ v: UInt64) {
        var x = v
        while x >= 0x80 {
            data.append(UInt8(x & 0x7F | 0x80))
            x >>= 7
        }
        data.append(UInt8(x))
    }

    // MARK: - Decoders

    /// One BLE outer fragment, fully decoded.
    struct OuterFragment {
        let index: UInt64
        let seq: UInt64
        let numFrags: UInt64
        let payload: Data
    }

    /// Decode a single RX notification into its outer-wrapper fields.
    static func parseOuterFragment(_ data: Data) -> OuterFragment? {
        var p = 0
        var index: UInt64 = 0
        var seq: UInt64 = 0
        var numFrags: UInt64 = 1
        var payload = Data()

        while p < data.count {
            guard let key = readVarint(data, &p) else { return nil }
            let tag = key >> 3
            let wire = key & 0x7
            switch (tag, wire) {
            case (1, 0):
                guard let v = readVarint(data, &p) else { return nil }
                index = v
            case (2, 0):
                guard let v = readVarint(data, &p) else { return nil }
                seq = v
            case (3, 0):
                guard let v = readVarint(data, &p) else { return nil }
                numFrags = v
            case (4, 2):
                guard let v = readBytes(data, &p) else { return nil }
                payload = v
            default:
                if !skipField(data, &p, wire: wire) { return nil }
            }
        }
        return OuterFragment(index: index, seq: seq, numFrags: numFrags, payload: payload)
    }

    /// One real-time inner message decoded from a (reassembled) payload.
    struct RealTimeMessage {
        var timestampMs: UInt64? = nil
        var offset: UInt64? = nil
        var opusFrames: [Data] = []
        var recordingStart: Bool = false
        var recordingStop: Bool = false
    }

    /// Parse the inner application protobuf from real-time mode.
    /// Tags per handoff §5:
    ///   0x08 (1 varint)        timestamp_ms
    ///   0x10 (2 varint)        offset
    ///   0x1A (3 length-delim)  audio_chunk wrapper { 0x12: opus_data }
    ///   0x40 (8 varint)        recording_start
    ///   0x48 (9 varint)        recording_stop
    static func parseRealTimeMessage(_ payload: Data) -> RealTimeMessage {
        var msg = RealTimeMessage()
        var p = 0
        while p < payload.count {
            guard let key = readVarint(payload, &p) else { break }
            let tag = key >> 3
            let wire = key & 0x7
            switch (tag, wire) {
            case (1, 0):
                msg.timestampMs = readVarint(payload, &p)
            case (2, 0):
                msg.offset = readVarint(payload, &p)
            case (3, 2):
                if let chunk = readBytes(payload, &p) {
                    msg.opusFrames.append(contentsOf: parseAudioChunk(chunk))
                }
            case (8, 0):
                msg.recordingStart = (readVarint(payload, &p) ?? 0) == 1
            case (9, 0):
                msg.recordingStop = (readVarint(payload, &p) ?? 0) == 1
            default:
                if !skipField(payload, &p, wire: wire) { break }
            }
        }
        return msg
    }

    /// audio_chunk wrapper: { 2 length-delim: opus bytes }
    private static func parseAudioChunk(_ data: Data) -> [Data] {
        var frames: [Data] = []
        var p = 0
        while p < data.count {
            guard let key = readVarint(data, &p) else { break }
            let tag = key >> 3
            let wire = key & 0x7
            if tag == 2, wire == 2 {
                if let f = readBytes(data, &p) { frames.append(f) }
            } else {
                if !skipField(data, &p, wire: wire) { break }
            }
        }
        return frames
    }

    // MARK: - Varint / wire helpers

    private static func readVarint(_ data: Data, _ p: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while p < data.count {
            let b = data[data.startIndex + p]
            p += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    private static func readBytes(_ data: Data, _ p: inout Int) -> Data? {
        guard let len = readVarint(data, &p) else { return nil }
        let end = p + Int(len)
        guard end <= data.count else { return nil }
        let s = data.startIndex
        let out = data.subdata(in: (s + p)..<(s + end))
        p = end
        return out
    }

    private static func skipField(_ data: Data, _ p: inout Int, wire: UInt64) -> Bool {
        switch wire {
        case 0:
            return readVarint(data, &p) != nil
        case 2:
            return readBytes(data, &p) != nil
        case 1:
            p += 8
            return p <= data.count
        case 5:
            p += 4
            return p <= data.count
        default:
            return false
        }
    }

    // MARK: - Robust Opus + storage-mode decoders

    /// Known Opus mono SILK/CELT TOC bytes at 16 kHz (per handoff §5).
    private static let opusTocBytes: Set<UInt8> = [
        0xB8, 0x78, 0xF8, 0xB0, 0x70, 0xF0,
    ]

    /// Recursively walk a protobuf payload and extract every length-delimited
    /// field whose value plausibly *is* an Opus frame (starts with a known
    /// TOC byte and is in the typical 10–200 byte size range).
    ///
    /// This is intentionally tolerant of spec drift: live testing against
    /// firmware 1.1.5 showed Opus frames buried two-to-three layers deeper
    /// than the handoff documented. Walking by signature avoids hard-coding
    /// the exact nesting.
    static func extractOpusFrames(_ payload: Data) -> [Data] {
        var frames: [Data] = []
        walkForOpus(payload, &frames)
        return frames
    }

    private static func walkForOpus(_ data: Data, _ out: inout [Data]) {
        var p = 0
        while p < data.count {
            guard let key = readVarint(data, &p) else { return }
            let wire = key & 0x7
            switch wire {
            case 0:
                _ = readVarint(data, &p)
            case 2:
                guard let bytes = readBytes(data, &p) else { return }
                if isOpusFrame(bytes) {
                    out.append(bytes)
                } else {
                    walkForOpus(bytes, &out)
                }
            case 1:
                p += 8
            case 5:
                p += 4
            default:
                return
            }
        }
    }

    private static func isOpusFrame(_ data: Data) -> Bool {
        guard data.count >= 10, data.count <= 250 else { return false }
        return opusTocBytes.contains(data[data.startIndex])
    }

    /// Extract the largest plausible page index from the payload's outer
    /// `PendantStorageMessage` (handoff §6). Field 5 = flash_page_index;
    /// field 4 = sequence (used as fallback). Used to drive ACKs.
    static func extractMaxPageIndex(_ payload: Data) -> UInt64? {
        // Storage messages arrive wrapped as outer.field 2 length-delim.
        // We accept either the wrapper or the bare body.
        guard let body = findFieldBytes(payload, tag: 2) ?? findFieldBytes(payload, tag: 5)
        else {
            // No outer storage envelope — try the payload directly.
            return scanForPageIndex(payload)
        }
        return scanForPageIndex(body)
    }

    private static func scanForPageIndex(_ data: Data) -> UInt64? {
        // Top-level field 5 varint (= flash_page_index) preferred,
        // fall back to field 4 varint (= sequence).
        if let v = findFieldVarint(data, tag: 5), v > 0 { return v }
        if let v = findFieldVarint(data, tag: 4), v > 0 { return v }
        return nil
    }

    private static func findFieldBytes(_ data: Data, tag: UInt64) -> Data? {
        var p = 0
        while p < data.count {
            guard let key = readVarint(data, &p) else { return nil }
            let t = key >> 3
            let wire = key & 0x7
            if t == tag, wire == 2 {
                return readBytes(data, &p)
            }
            if !skipField(data, &p, wire: wire) { return nil }
        }
        return nil
    }

    private static func findFieldVarint(_ data: Data, tag: UInt64) -> UInt64? {
        var p = 0
        while p < data.count {
            guard let key = readVarint(data, &p) else { return nil }
            let t = key >> 3
            let wire = key & 0x7
            if t == tag, wire == 0 {
                return readVarint(data, &p)
            }
            if !skipField(data, &p, wire: wire) { return nil }
        }
        return nil
    }

    // MARK: - Storage-mode Opus extraction (mirrors Omi's reference)

    /// Strict storage-mode Opus extractor. Walks the canonical envelope per
    /// the Omi Swift desktop client (`extractOpusFramesFromFlashPage` in
    /// `LimitlessDeviceConnection.swift`):
    ///
    ///   RX payload
    ///     → PendantStorageMessage (outer field 2 length-delim)
    ///       → FlashPage (field 6 length-delim)
    ///         → AudioChunk[] (repeated field 3 length-delim, tag 0x1a)
    ///           → audio_payload (field 2 length-delim, tag 0x12)
    ///             → raw Opus frame bytes (first byte = TOC)
    ///
    /// Real-time mode is shallower; if this returns empty, the caller
    /// should fall back to the signature-driven `extractOpusFrames`.
    ///
    /// Reference: BasedHardware/omi `LimitlessDeviceConnection.swift`
    /// (handleStorageBuffer + parseFlashPageInfo + extractOpusFramesFromFlashPage)
    /// and the Dart equivalent in `app/lib/services/devices/limitless_connection.dart`.
    static func extractOpusFromStorage(_ payload: Data) -> [Data] {
        // Step 1: unwrap outer envelope → PendantStorageMessage body
        guard let storageMsg = findFieldBytes(payload, tag: 2) else { return [] }
        // Step 2: unwrap → FlashPage body
        guard let flashPage = findFieldBytes(storageMsg, tag: 6) else { return [] }
        // Step 3: walk FlashPage for repeated AudioChunk (tag 3 length-delim)
        var frames: [Data] = []
        var p = 0
        while p < flashPage.count {
            guard let key = readVarint(flashPage, &p) else { break }
            let tag = key >> 3
            let wire = key & 0x7
            if tag == 3, wire == 2 {
                guard let chunk = readBytes(flashPage, &p) else { break }
                extractOpusFromAudioChunk(chunk, into: &frames)
            } else {
                if !skipField(flashPage, &p, wire: wire) { break }
            }
        }
        return frames
    }

    /// Inside an AudioChunk: pull audio_payload (tag 2 length-delim).
    /// Per Omi's reference the payload IS the raw Opus frame bytes.
    /// In our captured wire format we sometimes see a further field-4
    /// wrapper inside, so we accept either shape.
    private static func extractOpusFromAudioChunk(_ chunk: Data, into frames: inout [Data]) {
        var p = 0
        while p < chunk.count {
            guard let key = readVarint(chunk, &p) else { break }
            let tag = key >> 3
            let wire = key & 0x7
            if tag == 2, wire == 2 {
                guard let payload = readBytes(chunk, &p) else { break }
                if let first = payload.first, isValidOpusTOC(first) {
                    frames.append(payload)
                } else if let inner = findFieldBytes(payload, tag: 4),
                          let firstInner = inner.first,
                          isValidOpusTOC(firstInner) {
                    frames.append(inner)
                }
            } else {
                if !skipField(chunk, &p, wire: wire) { break }
            }
        }
    }

    /// Strict TOC byte check — must match a known Opus mode the pendant
    /// emits. Safer than a generic length-delimited heuristic which
    /// generates false positives on inner protobuf tags that happen to
    /// share a high bit pattern.
    static func isValidOpusTOC(_ byte: UInt8) -> Bool {
        return [0xB8, 0xB0, 0x78, 0xF0, 0xF8, 0x70].contains(byte)
    }

    /// VAD recording boundary flags as set by the firmware. Walks the entire
    /// payload tree — `did_start_recording` (tag 8) and `did_stop_recording`
    /// (tag 9) appear inside AudioChunk wrappers, sometimes nested 3-4
    /// levels deep. We treat *any* such flag with a non-zero value as a
    /// boundary signal.
    struct RecordingFlags {
        var didStartRecording: Bool = false
        var didStopRecording: Bool = false
    }

    static func extractRecordingFlags(_ payload: Data) -> RecordingFlags {
        var flags = RecordingFlags()
        walkForFlags(payload, &flags)
        return flags
    }

    private static func walkForFlags(_ data: Data, _ flags: inout RecordingFlags) {
        var p = 0
        while p < data.count {
            guard let key = readVarint(data, &p) else { return }
            let tag = key >> 3
            let wire = key & 0x7
            switch wire {
            case 0:
                guard let v = readVarint(data, &p) else { return }
                // The firmware encodes "no flag" as 0 (or a sentinel like -1
                // / max-u64). We only treat the canonical `1` as a boundary.
                if tag == 8, v == 1 { flags.didStartRecording = true }
                if tag == 9, v == 1 { flags.didStopRecording = true }
            case 2:
                guard let bytes = readBytes(data, &p) else { return }
                walkForFlags(bytes, &flags)
            case 1:
                p += 8
            case 5:
                p += 4
            default:
                return
            }
        }
    }
}

/// Reassembles BLE fragments into complete outer payloads.
final class OuterReassembler {
    private var pending: [UInt64: [UInt64: Data]] = [:]
    private var expected: [UInt64: UInt64] = [:]

    /// Feed one fragment. Returns the assembled payload when complete.
    func feed(_ fragment: PendantWire.OuterFragment) -> Data? {
        if fragment.numFrags <= 1 {
            return fragment.payload
        }
        var bucket = pending[fragment.index] ?? [:]
        bucket[fragment.seq] = fragment.payload
        pending[fragment.index] = bucket
        expected[fragment.index] = fragment.numFrags

        guard UInt64(bucket.count) == fragment.numFrags else { return nil }
        var assembled = Data()
        for i in 0..<fragment.numFrags {
            guard let part = bucket[i] else { return nil }  // missing fragment
            assembled.append(part)
        }
        pending.removeValue(forKey: fragment.index)
        expected.removeValue(forKey: fragment.index)
        return assembled
    }
}
