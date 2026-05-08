import Foundation

/// Anthropic Claude client + OpenAI-compatible custom-endpoint dispatch.
enum AIError: LocalizedError {
    case missingKey
    case http(Int, String)
    case parse(String)
    var errorDescription: String? {
        switch self {
        case .missingKey: return "No Anthropic API key configured. Open Settings."
        case .http(let s, let msg): return "API \(s): \(msg)"
        case .parse(let s): return "Parse error: \(s)"
        }
    }
}

struct SummaryResult {
    let markdown: String
    let model: String
    let generatedAt: Date
}

struct ActionItemsResult {
    let items: ActionItems
    let model: String
    let generatedAt: Date
}

@MainActor
final class AnthropicAI {
    static let shared = AnthropicAI()

    func summarize(config: AppConfig,
                   paragraphs: [Paragraph],
                   speakerNames: [String: String]) async throws -> SummaryResult {
        let transcript = renderTranscript(paragraphs, names: speakerNames)
        let system = Self.summarySystem
        let user = "Transcript:\n\n\(transcript)"
        let (text, model) = try await call(config: config, system: system, user: user, maxTokens: 2048)
        return SummaryResult(markdown: text.trimmingCharacters(in: .whitespacesAndNewlines),
                             model: model, generatedAt: Date())
    }

    func notes(config: AppConfig,
               paragraphs: [Paragraph],
               speakerNames: [String: String]) async throws -> SummaryResult {
        let transcript = renderTranscript(paragraphs, names: speakerNames)
        let user = "Transcript:\n\n\(transcript)"
        let (text, model) = try await call(config: config, system: Self.notesSystem, user: user, maxTokens: 2048)
        return SummaryResult(markdown: text.trimmingCharacters(in: .whitespacesAndNewlines),
                             model: model, generatedAt: Date())
    }

    func actionItems(config: AppConfig,
                     paragraphs: [Paragraph],
                     speakerNames: [String: String]) async throws -> ActionItemsResult {
        let transcript = renderTranscript(paragraphs, names: speakerNames)
        let today = Date().formatted(.iso8601.year().month().day())
        let system = Self.actionsSystem.replacingOccurrences(of: "<<TODAY>>", with: today)
        let user = "Transcript:\n\n\(transcript)"
        let (text, model) = try await call(config: config, system: system, user: user, maxTokens: 3072)
        let items = try parseActions(from: text)
        return ActionItemsResult(items: items, model: model, generatedAt: Date())
    }

    // MARK: - Dispatch

    private func call(config: AppConfig, system: String, user: String,
                      maxTokens: Int) async throws -> (String, String) {
        if config.customModelEnabled,
           !config.customEndpoint.isEmpty,
           !config.customModelId.isEmpty {
            let text = try await callOpenAICompatible(
                endpoint: config.customEndpoint,
                apiKey: config.customApiKey,
                model: config.customModelId,
                system: system, user: user, maxTokens: maxTokens)
            return (text, config.customModelId)
        }
        guard !config.anthropicApiKey.isEmpty else { throw AIError.missingKey }
        let text = try await callAnthropic(
            apiKey: config.anthropicApiKey,
            model: config.anthropicModel,
            system: system, user: user, maxTokens: maxTokens)
        return (text, config.anthropicModel)
    }

    private func callAnthropic(apiKey: String, model: String, system: String,
                               user: String, maxTokens: Int) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AIError.parse("no response")
        }
        guard (200...299).contains(http.statusCode) else {
            let str = String(data: data, encoding: .utf8) ?? ""
            throw AIError.http(http.statusCode, str.prefix(240).description)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let first = content.first,
              let text = first["text"] as? String else {
            throw AIError.parse("unexpected response shape")
        }
        return text
    }

    private func callOpenAICompatible(endpoint: String, apiKey: String, model: String,
                                       system: String, user: String,
                                       maxTokens: Int) async throws -> String {
        let base = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let url = base.hasSuffix("/chat/completions")
            ? URL(string: base)!
            : URL(string: "\(base)/chat/completions")!

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw AIError.parse("no response") }
        guard (200...299).contains(http.statusCode) else {
            let str = String(data: data, encoding: .utf8) ?? ""
            throw AIError.http(http.statusCode, str.prefix(240).description)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw AIError.parse("unexpected OpenAI-compat response")
        }
        return text
    }

    // MARK: - Helpers

    private func renderTranscript(_ paragraphs: [Paragraph],
                                  names: [String: String]) -> String {
        let speakers = Set(paragraphs.map(\.speaker))
        let multi = speakers.count > 1
        return paragraphs.map { p -> String in
            let label = names[String(p.speaker)] ?? "Speaker \(p.speaker)"
            return multi ? "\(label): \(p.text)" : p.text
        }.joined(separator: "\n\n")
    }

    private func parseActions(from text: String) throws -> ActionItems {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "```json") ?? s.range(of: "```") {
            if let end = s.range(of: "```", range: range.upperBound..<s.endIndex) {
                s = String(s[range.upperBound..<end.lowerBound])
            }
        }
        if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}") {
            s = String(s[start...end])
        }
        guard let data = s.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIError.parse("could not parse JSON")
        }
        var items = ActionItems()
        if let team = json["team"] as? [[String: Any]] {
            items.team = team.map(decodeItem)
        }
        if let by = json["byPerson"] as? [String: [[String: Any]]] {
            for (k, list) in by { items.byPerson[k] = list.map(decodeItem) }
        }
        return items
    }

    private func decodeItem(_ d: [String: Any]) -> ActionItem {
        ActionItem(
            action: (d["action"] as? String ?? "").trimmingCharacters(in: .whitespaces),
            context: (d["context"] as? String ?? "").trimmingCharacters(in: .whitespaces),
            due: d["due"] as? String
        )
    }

    private static let summarySystem = """
You summarize meeting and conversation transcripts.

Produce a concise summary in Markdown with these sections, in this order:

## Overview
2-3 sentences capturing what this conversation was about and the participants' goals.

## Key Topics
Bulleted list of the main topics. Be specific.

## Decisions
Bulleted list of decisions made. Use "(none)" if there were no decisions.

## Notable Quotes
2-4 short verbatim quotes attributed by speaker name.

Output Markdown only — no preamble.
"""

    private static let notesSystem = """
You produce concise meeting notes from a transcript. Distinct from a summary — notes are skimmable bullets capturing what was actually said.

Format in Markdown:

## Discussed
- 4–8 bullet points of substance, written in the past tense ("Jason proposed X", "Rob raised concerns about Y"). Use real names from the transcript when speakers are identified.
- Sub-bullets for specific quotes or numbers worth preserving.

## Decisions
- Bullet points of decisions made. Use "(none)" if no decisions.

## Open questions
- Things raised but not resolved. Use "(none)" if nothing.

## Next steps
- Concrete actions someone said they would do, with the owner's name. Use "(none)" if nothing.

Notes should let someone who didn't attend skim the meeting in 60 seconds. Be specific. Don't pad.
"""

    private static let actionsSystem = """
Extract action items from this transcript.

Return ONLY valid JSON:
{
  "team": [{"action":"…","context":"…","due":"YYYY-MM-DD or null"}],
  "byPerson": {"<Name>":[{"action":"…","context":"…","due":null}]}
}

Rules:
- "team" = group items with no single owner.
- "byPerson" = items with a clear owner. Key by their real name from the transcript.
- "action" = imperative phrase ≤ 12 words.
- "context" = optional ≤ 25-word reason. Empty string if none.
- "due" = ISO date if mentioned (relative dates resolved against <<TODAY>>), else null.
- If no actions: {"team":[],"byPerson":{}}.
- Output JSON only.
"""
}
