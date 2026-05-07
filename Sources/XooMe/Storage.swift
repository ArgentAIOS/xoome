import Foundation

enum Storage {
    static let appSupportRoot: URL = {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory,
                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("XooMe", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var transcriptsDir: URL {
        let url = appSupportRoot.appendingPathComponent("transcripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var recordingsDir: URL {
        let url = appSupportRoot.appendingPathComponent("recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var configURL: URL {
        appSupportRoot.appendingPathComponent("config.json")
    }

    // MARK: - Config

    static func loadConfig() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              var cfg = try? JSONDecoder().decode(AppConfig.self, from: data)
        else {
            var seeded = AppConfig()
            seeded.deepgramApiKey = readEnvKey("DEEPGRAM_API_KEY") ?? ""
            seeded.anthropicApiKey = readEnvKey("ANTHROPIC_API_KEY") ?? ""
            return seeded
        }
        if cfg.deepgramApiKey.isEmpty {
            cfg.deepgramApiKey = readEnvKey("DEEPGRAM_API_KEY") ?? ""
        }
        if cfg.anthropicApiKey.isEmpty {
            cfg.anthropicApiKey = readEnvKey("ANTHROPIC_API_KEY") ?? ""
        }
        return cfg
    }

    static func saveConfig(_ cfg: AppConfig) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    private static func readEnvKey(_ name: String) -> String? {
        if let v = ProcessInfo.processInfo.environment[name], !v.isEmpty {
            return v
        }
        let candidates = [
            NSHomeDirectory() + "/code/xoom/.env",
            NSHomeDirectory() + "/.api_keys",
            NSHomeDirectory() + "/Library/Application Support/Transcriber/config.json",
            NSHomeDirectory() + "/Library/Application Support/XooMe/config.json",
        ]
        for path in candidates {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            // simple parser: NAME=value or "NAME": "value"
            for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                let s = line.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("\(name)") || s.contains("\"\(name)\"") {
                    if let eq = s.range(of: "=") {
                        let v = s[eq.upperBound...]
                            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                        if !v.isEmpty { return String(v) }
                    } else if let colon = s.range(of: ":") {
                        let raw = s[colon.upperBound...]
                            .trimmingCharacters(in: CharacterSet(charactersIn: " \"',"))
                        if !raw.isEmpty { return String(raw) }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Transcripts

    static func listTranscripts() -> [TranscriptRecord] {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: transcriptsDir,
                                                includingPropertiesForKeys: nil)) ?? []
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let records: [TranscriptRecord] = urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let r = try? dec.decode(TranscriptRecord.self, from: data)
                else { return nil }
                return r
            }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    static func loadTranscript(id: UUID) -> TranscriptRecord? {
        let url = transcriptsDir.appendingPathComponent("\(id.uuidString).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(TranscriptRecord.self, from: data)
    }

    @discardableResult
    static func saveTranscript(_ rec: TranscriptRecord) -> TranscriptRecord {
        var r = rec
        r.updatedAt = Date()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let url = transcriptsDir.appendingPathComponent("\(r.id.uuidString).json")
        if let data = try? enc.encode(r) {
            try? data.write(to: url, options: .atomic)
        }
        return r
    }

    static func deleteTranscript(id: UUID) {
        let url = transcriptsDir.appendingPathComponent("\(id.uuidString).json")
        try? FileManager.default.removeItem(at: url)
        // Also remove any audio file
        let audio = recordingsDir.appendingPathComponent("\(id.uuidString).m4a")
        try? FileManager.default.removeItem(at: audio)
    }
}
