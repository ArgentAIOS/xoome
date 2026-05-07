import Foundation
import os.log

private let dgLog = Logger(subsystem: "com.jasonbrashear.xoome", category: "deepgram")

/// Streams 16 kHz mono Int16 PCM to Deepgram's WebSocket and emits
/// transcript events back to the UI.
@MainActor
final class DeepgramStream: NSObject {
    var onTranscript: (([Paragraph], String) -> Void)?
    var onError: ((Error) -> Void)?
    var onClose: (() -> Void)?

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var finalParagraphs: [Paragraph] = []
    private var partialBuffer: String = ""
    private var partialSpeaker: Int? = nil
    private var interim: String = ""
    private var isOpen = false

    var paragraphs: [Paragraph] {
        var out = finalParagraphs
        if !partialBuffer.isEmpty {
            out.append(Paragraph(speaker: partialSpeaker ?? 0, text: partialBuffer))
        }
        return out
    }

    func open(apiKey: String, numSpeakersHint: Int? = nil) throws {
        let params = [
            "model": "nova-2",
            "encoding": "linear16",
            "sample_rate": "16000",
            "channels": "1",
            "punctuate": "true",
            "smart_format": "true",
            "interim_results": "true",
            "diarize": "true",
            "endpointing": "300",
        ]
        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }

        var req = URLRequest(url: comps.url!)
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")

        let cfg = URLSessionConfiguration.default
        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: req)
        task.resume()
        self.session = session
        self.task = task

        dgLog.info("WS open url=\(comps.url!.absoluteString, privacy: .public)")
        isOpen = true
        listen()
    }

    private var totalBytesSent: Int = 0
    func send(_ pcm: Data) {
        guard isOpen, let task else { return }
        totalBytesSent += pcm.count
        task.send(.data(pcm)) { [weak self] err in
            if let err {
                Task { @MainActor in
                    dgLog.error("WS send error: \(err.localizedDescription, privacy: .public)")
                    self?.onError?(err)
                }
            }
        }
    }

    func close() async {
        dgLog.info("WS close (sent \(self.totalBytesSent, privacy: .public)B total)")
        isOpen = false
        if let task {
            let msg = #"{"type":"CloseStream"}"#
            try? await task.send(.string(msg))
            try? await Task.sleep(nanoseconds: 200_000_000)
            task.cancel(with: .normalClosure, reason: nil)
        }
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
        flushPartial()
        onClose?()
    }

    // MARK: - Listening

    private func listen() {
        guard let task else { return }
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    self.onError?(error)
                case .success(let msg):
                    switch msg {
                    case .string(let s): self.handleMessage(s)
                    case .data(let d):
                        if let s = String(data: d, encoding: .utf8) {
                            self.handleMessage(s)
                        }
                    @unknown default: break
                    }
                    self.listen()
                }
            }
        }
    }

    private func handleMessage(_ text: String) {
        dgLog.info("WS msg \(text.prefix(200), privacy: .public)")
        guard let data = text.data(using: .utf8) else { return }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if (json["type"] as? String) == "Metadata" { return }

        let isFinal = (json["is_final"] as? Bool) ?? false
        guard let channel = json["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]],
              let alt = alts.first,
              let transcript = alt["transcript"] as? String,
              !transcript.isEmpty
        else { return }

        if isFinal {
            appendFinal(alt: alt)
            interim = ""
        } else {
            interim = transcript
        }
        onTranscript?(paragraphs, interim)
    }

    private func appendFinal(alt: [String: Any]) {
        let words = (alt["words"] as? [[String: Any]]) ?? []
        if words.isEmpty {
            let text = (alt["transcript"] as? String) ?? ""
            if !text.isEmpty { pushWord(speaker: partialSpeaker ?? 0, word: text) }
            return
        }
        for w in words {
            let speaker = (w["speaker"] as? Int) ?? 0
            let word = (w["punctuated_word"] as? String) ?? (w["word"] as? String) ?? ""
            pushWord(speaker: speaker, word: word)
        }
    }

    private func pushWord(speaker: Int, word: String) {
        if partialSpeaker == nil {
            partialSpeaker = speaker
            partialBuffer = word
            return
        }
        if speaker == partialSpeaker {
            partialBuffer += " " + word
            return
        }
        finalParagraphs.append(Paragraph(speaker: partialSpeaker ?? 0,
                                         text: partialBuffer.trimmingCharacters(in: .whitespaces)))
        partialSpeaker = speaker
        partialBuffer = word
    }

    private func flushPartial() {
        let trimmed = partialBuffer.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            finalParagraphs.append(Paragraph(speaker: partialSpeaker ?? 0, text: trimmed))
        }
        partialBuffer = ""
        partialSpeaker = nil
    }
}
