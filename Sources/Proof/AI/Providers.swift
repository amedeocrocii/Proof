import Foundation

// MARK: Shared types

struct ParagraphPayload {
    let id: Int
    let text: String
    let language: String        // "en", "it", "mixed en/it", or "unknown"
    let contextBefore: String
    let contextAfter: String
}

struct CheckRequest {
    let paragraphs: [ParagraphPayload]
    let maxPerParagraph: Int
    let styleRules: String
}

struct RawIssue {
    let paragraphID: Int
    let original: String
    let replacement: String
    let category: String
    let reason: String
    let contextBefore: String
    let contextAfter: String
}

struct CheckResult {
    let issues: [RawIssue]
    let inputTokens: Int
    let outputTokens: Int
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    /// Start of the model's raw answer. Only shown by Settings → Test (synthetic sentence).
    var rawPreview: String = ""
}

enum ProviderError: LocalizedError {
    case http(Int, String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let msg): return "HTTP \(code): \(msg)"
        case .badResponse(let msg): return "Unexpected response: \(msg)"
        }
    }
}

protocol CheckProvider {
    var displayName: String { get }
    func check(_ request: CheckRequest) async throws -> CheckResult
}

/// Ephemeral session: no response cache or cookies written to disk.
let proofURLSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 25
    config.urlCache = nil
    return URLSession(configuration: config)
}()

// MARK: Prompt

enum Prompt {
    static func system(maxPerParagraph: Int, styleRules: String) -> String {
        """
        You are a careful, conservative proofreader working inside the user's text fields. You return problems; you never rewrite whole texts.

        What to flag:
        - Real errors: spelling, grammar, agreement, punctuation, wrong word, missing word. Category "correctness".
        - Wording that is clearly better, not just different: "clarity" (hard to follow, ambiguous), "concision" (wordy, redundant), "tone" (clashes with the user's style rules or sounds off for the context).
        - Every misspelled word, typo, missing or wrong accent (Italian: pero → però, perche → perché, e' → è, piu → più) and grammar error MUST be reported, however small. These are never a matter of taste and do not count toward any limit.
        - Check each paragraph on its own and report errors in every paragraph, not just the first.
        - Style suggestions (clarity, concision, tone): at most \(maxPerParagraph) per paragraph, only when clearly better. Do not flag personal taste. Zero style suggestions is a normal answer.

        Languages:
        - Each paragraph has a lang label (English "en", Italian "it", or mixed). Write every replacement in the paragraph's own language.
        - Never translate. Never turn Italian into English or English into Italian. In mixed paragraphs keep each word in the language the user chose.

        Never change:
        - The user's voice, meaning or formatting (line breaks, lists, capitalisation style, emoji).
        - Names, tickers, numbers, amounts, dates, URLs, email addresses, file paths, code, @mentions, #hashtags. Keep them exactly as written.

        How to report each issue:
        - paragraph_id: the id of the paragraph.
        - original: the exact text to replace, copied character for character from that paragraph. Keep it as short as possible (a word or short phrase).
        - replacement: only the text that replaces original. Empty string means delete it.
        - context_before / context_after: up to 25 characters immediately before / after original in the paragraph, copied exactly ("" at the start or end).
        - category: correctness, clarity, concision or tone.
        - reason: one short line in English, e.g. "Subject-verb agreement" or "Wordy".
        - Text inside <context> blocks is there only to help you understand. Never report issues in it.

        The user's style rules. Every replacement you write must follow them, and you may flag clear violations in the text:
        \(styleRules)
        """
    }

    /// For providers without tool calling (OpenAI-compatible, Ollama, Apple on-device).
    static let jsonOutputInstruction = """


        Output format: reply with only a JSON object, no prose, shaped like
        {"issues":[{"paragraph_id":1,"original":"...","replacement":"...","category":"correctness","reason":"...","context_before":"...","context_after":"..."}]}
        Use {"issues":[]} when there is nothing to report.
        """

    static func stripCodeFence(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            if let nl = t.firstIndex(of: "\n") { t = String(t[t.index(after: nl)...]) }
            if t.hasSuffix("```") { t = String(t.dropLast(3)) }
        }
        return t
    }

    static func user(_ paragraphs: [ParagraphPayload]) -> String {
        var out = "Check the paragraphs below. Report issues only inside <paragraph> blocks.\n\n"
        for p in paragraphs {
            if !p.contextBefore.isEmpty { out += "<context>\(p.contextBefore)</context>\n" }
            out += "<paragraph id=\"\(p.id)\" lang=\"\(p.language)\">\(p.text)</paragraph>\n"
            if !p.contextAfter.isEmpty { out += "<context>\(p.contextAfter)</context>\n" }
            out += "\n"
        }
        return out
    }

    static let issueSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "issues": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "paragraph_id": ["type": "integer"],
                        "original": ["type": "string"],
                        "replacement": ["type": "string"],
                        "category": ["type": "string", "enum": ["correctness", "clarity", "concision", "tone"]],
                        "reason": ["type": "string"],
                        "context_before": ["type": "string"],
                        "context_after": ["type": "string"],
                    ],
                    "required": ["paragraph_id", "original", "replacement", "category", "reason",
                                 "context_before", "context_after"],
                ],
            ],
        ],
        "required": ["issues"],
    ]

    /// Accepts the list as a JSON array, as a JSON string containing the array (some
    /// models stringify tool arguments), or wrapped in another {"issues": ...} object.
    static func parseIssues(_ value: Any?) -> [RawIssue] {
        if let array = value as? [[String: Any]] { return parseIssueArray(array) }
        if let string = value as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(string.utf8)) {
            if let dict = decoded as? [String: Any] { return parseIssues(dict["issues"]) }
            return parseIssues(decoded)
        }
        if let dict = value as? [String: Any] { return parseIssues(dict["issues"]) }
        return []
    }

    static func preview(_ value: Any?) -> String {
        guard let value else { return "(nothing)" }
        if let data = try? JSONSerialization.data(withJSONObject: value),
           let s = String(data: data, encoding: .utf8) { return String(s.prefix(400)) }
        return String(String(describing: value).prefix(400))
    }

    private static func parseIssueArray(_ array: [[String: Any]]) -> [RawIssue] {
        array.compactMap { d in
            guard let original = d["original"] as? String,
                  let replacement = d["replacement"] as? String else { return nil }
            let pid = (d["paragraph_id"] as? Int) ?? Int((d["paragraph_id"] as? String) ?? "") ?? -1
            return RawIssue(
                paragraphID: pid,
                original: original,
                replacement: replacement,
                category: (d["category"] as? String) ?? "correctness",
                reason: (d["reason"] as? String) ?? "",
                contextBefore: (d["context_before"] as? String) ?? "",
                contextAfter: (d["context_after"] as? String) ?? "")
        }
    }
}

// MARK: Anthropic

struct AnthropicProvider: CheckProvider {
    let apiKey: String
    let model: String
    var displayName: String { "Claude (\(model))" }

    // API version 2026-10-21 removed temperature/top_p/top_k, so none are sent.
    static let apiVersion = "2026-10-21"
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    func check(_ request: CheckRequest) async throws -> CheckResult {
        let tool: [String: Any] = [
            "name": "report_issues",
            "description": "Report the writing issues found in the paragraphs. Use an empty list if there are none.",
            "input_schema": Prompt.issueSchema,
        ]
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            // Token saver: tools + system prompt are identical on every check, so they are
            // cached and billed at a tenth of the input price on repeat checks.
            "system": [[
                "type": "text",
                "text": Prompt.system(maxPerParagraph: request.maxPerParagraph, styleRules: request.styleRules),
                "cache_control": ["type": "ephemeral"],
            ]],
            "messages": [["role": "user", "content": Prompt.user(request.paragraphs)]],
            "tools": [tool],
            "tool_choice": ["type": "tool", "name": "report_issues"],
        ]

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await proofURLSession.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "request failed"
            throw ProviderError.http(status, msg)
        }
        guard let content = json["content"] as? [[String: Any]],
              let toolUse = content.first(where: { ($0["type"] as? String) == "tool_use" }),
              let input = toolUse["input"] as? [String: Any] else {
            throw ProviderError.badResponse("no tool_use block")
        }
        let usage = json["usage"] as? [String: Any] ?? [:]
        return CheckResult(
            issues: Prompt.parseIssues(input["issues"] ?? input),
            inputTokens: usage["input_tokens"] as? Int ?? 0,
            outputTokens: usage["output_tokens"] as? Int ?? 0,
            cacheReadTokens: usage["cache_read_input_tokens"] as? Int ?? 0,
            cacheWriteTokens: usage["cache_creation_input_tokens"] as? Int ?? 0,
            rawPreview: Prompt.preview(input))
    }
}

// MARK: OpenAI-compatible (OpenAI, OpenRouter, LM Studio, Ollama's /v1, ...)

struct OpenAICompatibleProvider: CheckProvider {
    let baseURL: URL
    let apiKey: String?
    let model: String
    var displayName: String { "\(model) @ \(baseURL.host ?? baseURL.absoluteString)" }

    func check(_ request: CheckRequest) async throws -> CheckResult {
        let system = Prompt.system(maxPerParagraph: request.maxPerParagraph, styleRules: request.styleRules)
            + Prompt.jsonOutputInstruction
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": Prompt.user(request.paragraphs)],
            ],
            "response_format": ["type": "json_object"],
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        // A local model can take a while to load into memory on the first request.
        if ["localhost", "127.0.0.1", "::1"].contains(baseURL.host ?? "") { req.timeoutInterval = 120 }
        if let apiKey, !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await proofURLSession.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "request failed"
            throw ProviderError.http(status, msg)
        }
        guard let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw ProviderError.badResponse("no message content")
        }
        let cleaned = Prompt.stripCodeFence(text)
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) as? [String: Any] else {
            throw ProviderError.badResponse("content was not JSON")
        }
        let usage = json["usage"] as? [String: Any] ?? [:]
        return CheckResult(
            issues: Prompt.parseIssues(obj["issues"] ?? obj),
            inputTokens: usage["prompt_tokens"] as? Int ?? 0,
            outputTokens: usage["completion_tokens"] as? Int ?? 0,
            rawPreview: String(cleaned.prefix(400)))
    }
}
