import Foundation
import COpus
import os.log

private let opusLog = Logger(subsystem: "com.jasonbrashear.xoome", category: "opus")

/// Decodes raw Opus frames (16 kHz mono) into Float32 PCM via libopus
/// (the reference C implementation from xiph.org).
///
/// We tried Apple's AudioToolbox Opus decoder first. It accepted the magic
/// cookie and returned non-zero sample counts, but the PCM it produced was
/// audible static — Apple's decoder doesn't handle the CELT-mode frames
/// (TOC 0xB8 = CELT WB 20 ms) the pendant emits. libopus handles every
/// mode the encoder uses; the API is three functions wide.
final class OpusDecoder {

    private let decoder: OpaquePointer

    enum DecoderError: Error, LocalizedError {
        case createFailed(Int32)
        case decodeFailed(Int32)
        var errorDescription: String? {
            switch self {
            case .createFailed(let s): return "opus_decoder_create failed (code \(s))"
            case .decodeFailed(let s): return "opus_decode failed (code \(s))"
            }
        }
    }

    init() throws {
        var error: Int32 = 0
        guard let dec = opus_decoder_create(16_000, 1, &error), error == 0 else {
            throw DecoderError.createFailed(error)
        }
        self.decoder = dec
        opusLog.info("libopus decoder ready (16 kHz mono)")
    }

    deinit {
        opus_decoder_destroy(decoder)
    }

    /// Decode one Opus frame into Float32 PCM at 16 kHz mono.
    /// libopus reads the TOC byte itself and figures out the frame duration;
    /// we just need a buffer big enough for the worst case (120 ms = 1920 samples).
    func decode(_ frame: Data) throws -> [Float] {
        let maxSamples: Int = 1920
        var pcm = [Float](repeating: 0, count: maxSamples)

        let decoded: Int32 = frame.withUnsafeBytes { rawPtr -> Int32 in
            guard let base = rawPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return -1
            }
            return pcm.withUnsafeMutableBufferPointer { out -> Int32 in
                guard let outBase = out.baseAddress else { return -1 }
                return opus_decode_float(
                    decoder,
                    base,
                    Int32(frame.count),
                    outBase,
                    Int32(maxSamples),
                    0  // decode_fec = no
                )
            }
        }

        if decoded < 0 {
            throw DecoderError.decodeFailed(decoded)
        }
        return Array(pcm.prefix(Int(decoded)))
    }
}
