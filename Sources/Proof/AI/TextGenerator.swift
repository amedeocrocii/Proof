import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Free-form text generation for the Touch Bar actions (rewrite, translate, explain…).
/// Uses the same provider, key, cost tracking and monthly cap as checking.
protocol TextGenerator {
    var displayName: String { get }
    func generate(system: String, user: String, maxTokens: Int) async throws -> GeneratedText
}

struct GeneratedText {
    let text: String
    /// Token counts in the same shape checking uses, so UsageStore records them the same way.
    let usage: CheckResult
}

private func usageOnly(input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0) -> CheckResult {
    CheckResult(issues: [], inputTokens: input, outputTokens: output,
                cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite)
}

extension AnthropicProvider: TextGenerator {
    func generate(system: String, user: String, maxTokens: Int) async throws -> GeneratedText {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": [[
                "type": "text",
                "text": system,
                "cache_control": ["type": "ephemeral"],
            ]],
            "messages": [["role": "user", "content": user]],
        ]
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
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
        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw ProviderError.badResponse("empty answer") }
        let u = json["usage"] as? [String: Any] ?? [:]
        return GeneratedText(text: text, usage: usageOnly(
            input: u["input_tokens"] as? Int ?? 0, output: u["output_tokens"] as? Int ?? 0,
            cacheRead: u["cache_read_input_tokens"] as? Int ?? 0,
            cacheWrite: u["cache_creation_input_tokens"] as? Int ?? 0))
    }
}

extension OpenAICompatibleProvider: TextGenerator {
    func generate(system: String, user: String, maxTokens: Int) async throws -> GeneratedText {
        // No max_tokens here: newer OpenAI models reject it, and the prompt already keeps answers short.
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = ["localhost", "127.0.0.1", "::1"].contains(baseURL.host ?? "") ? 120 : 45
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
              let text = message["content"] as? String, !text.isEmpty else {
            throw ProviderError.badResponse("no message content")
        }
        let u = json["usage"] as? [String: Any] ?? [:]
        return GeneratedText(text: text, usage: usageOnly(
            input: u["prompt_tokens"] as? Int ?? 0, output: u["completion_tokens"] as? Int ?? 0))
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
extension AppleProvider: TextGenerator {
    func generate(system: String, user: String, maxTokens: Int) async throws -> GeneratedText {
        let session = LanguageModelSession(instructions: system)
        let response = try await session.respond(to: user)
        return GeneratedText(text: response.content, usage: usageOnly(input: 0, output: 0))
    }
}
#endif

extension AppSettings {
    /// The model used for Touch Bar actions. Anthropic can use a stronger model than checking.
    var touchBarAnthropicModel: String {
        let o = TouchBarStore.shared.anthropicModelOverride.trimmingCharacters(in: .whitespaces)
        return o.isEmpty ? anthropicModel : o
    }

    func makeGenerator() -> TextGenerator? {
        switch provider {
        case .anthropic:
            guard let key = apiKey(for: .anthropic) else { return nil }
            return AnthropicProvider(apiKey: key, model: touchBarAnthropicModel)
        case .openAICompatible, .ollama:
            return makeProvider() as? TextGenerator
        case .appleOnDevice:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), AppleOnDevice.isAvailable { return AppleProvider() }
            #endif
            return nil
        }
    }

    /// Price for the Touch Bar's model (nil = free).
    var touchBarPrice: ModelPrice? {
        provider == .anthropic ? Pricing.anthropic(touchBarAnthropicModel) : price
    }
}
