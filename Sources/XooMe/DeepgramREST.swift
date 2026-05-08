import Foundation
import os.log

private let dgrLog = Logger(subsystem: "com.jasonbrashear.xoome", category: "deepgram-rest")

/// Pre-recorded file transcription via Deepgram's REST API. Used for
/// drag-and-drop uploads where we have a complete audio file to send.
enum DeepgramREST {

    enum Error: Swift.Error, LocalizedError {
        case missingKey
        case unsupportedFormat(String)
        case http(Int, String)
        case parse(String)
        var errorDescription: String? {
            switch self {
            case .missingKey: return "No Deepgram API key. Open Settings."
            case .unsupportedFormat(let ext): return "Unsupported audio format: .\(ext)"
            case .http(let s, let msg): return "Deepgram \(s): \(msg)"
            case .parse(let s): return "Parse error: \(s)"
            }
        }
    }

    static func transcribeFile(
        at url: URL,
        apiKey: String,
        diarize: Bool = true,
        numSpeakersHint: Int? = nil
    ) async throws -> (paragraphs: [Paragraph], duration: Double) {
        guard !apiKey.isEmpty else { throw Error.missingKey }
        let mime = mimeType(forExtension: url.pathExtension.lowercased())
        guard let mime else { throw Error.unsupportedFormat(url.pathExtension) }

        let data = try Data(contentsOf: url)
        dgrLog.info("uploading \(url.lastPathComponent, privacy: .public) (\(data.count, privacy: .public)B, \(mime, privacy: .public))")

        var comps = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        comps.queryItems = [
            URLQueryItem(name: "model", value: "nova-2"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "paragraphs", value: "true"),
            URLQueryItem(name: "diarize", value: String(diarize)),
        ]

        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 600

        let (responseData, response) = try await URLSession.shared.upload(for: req, from: data)
        guard let http = response as? HTTPURLResponse else {
            throw Error.parse("no HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: responseData, encoding: .utf8) ?? ""
            throw Error.http(http.statusCode, body.prefix(240).description)
        }

        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw Error.parse("response not JSON")
        }
        let duration =
            ((json["metadata"] as? [String: Any])?["duration"] as? Double) ?? 0
        let paragraphs = parseParagraphs(json: json)
        dgrLog.info("got \(paragraphs.count, privacy: .public) paragraphs, duration \(duration, privacy: .public)s")
        return (paragraphs, duration)
    }

    private static func parseParagraphs(json: [String: Any]) -> [Paragraph] {
        guard
            let results = json["results"] as? [String: Any],
            let channels = results["channels"] as? [[String: Any]],
            let firstChannel = channels.first,
            let alts = firstChannel["alternatives"] as? [[String: Any]],
            let alt = alts.first
        else { return [] }

        if let paragraphsBlob = alt["paragraphs"] as? [String: Any],
           let paragraphsArr = paragraphsBlob["paragraphs"] as? [[String: Any]] {
            var out: [Paragraph] = []
            for p in paragraphsArr {
                let speaker = p["speaker"] as? Int ?? 0
                let sentences = (p["sentences"] as? [[String: Any]]) ?? []
                let text = sentences.compactMap { $0["text"] as? String }.joined(separator: " ")
                if !text.isEmpty {
                    out.append(Paragraph(speaker: speaker, text: text))
                }
            }
            return out
        }

        if let transcript = alt["transcript"] as? String, !transcript.isEmpty {
            return [Paragraph(speaker: 0, text: transcript)]
        }
        return []
    }

    private static func mimeType(forExtension ext: String) -> String? {
        switch ext {
        case "m4a", "mp4", "aac": return "audio/mp4"
        case "mp3":              return "audio/mpeg"
        case "wav":              return "audio/wav"
        case "ogg":              return "audio/ogg"
        case "flac":             return "audio/flac"
        case "webm":             return "audio/webm"
        default:                 return nil
        }
    }
}
