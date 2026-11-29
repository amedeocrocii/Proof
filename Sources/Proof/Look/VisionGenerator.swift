import Foundation

/// One turn of a Look conversation. The screenshot rides on the first user turn.
struct VisionTurn {
    enum Role: String { case user, assistant }
    let role: Role
    let text: String
}

/// Answers questions about an image, streaming text as it arrives when the provider can.
protocol VisionGenerator {
    var displayName: String { get }
    func ask(system: String, image: Data, mediaType: String, turns: [VisionTurn], maxTokens: Int,
             onText: @escaping @MainActor (String) -> Void) async throws -> GeneratedText
}

private func usageOnly(input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0) -> CheckResult {
    CheckResult(issues: [], inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite)
}

/// Claude, streamed. The image is marked for prompt caching, so follow-up questions about the
/// same screenshot cost a fraction of the first one.
struct AnthropicVision: VisionGenerator {
    let apiKey: String
    let model: String
    var displayName: String { model }

    func ask(system: String, image: Data, mediaType: String, turns: [VisionTurn], maxTokens: Int,
             onText: @escaping @MainActor (String) -> Void) async throws -> GeneratedText {
        var messages: [[String: Any]] = []
        for (i, t) in turns.enumerated() {
            if i == 0 {
                messages.append(["role": "user", "content": [
                    ["type": "image",
                     "source": ["type": "base64", "media_type": mediaType, "data": image.base64EncodedString()],
                     "cache_control": ["type": "ephemeral"]],
                    ["type": "text", "text": t.text],
                ]])
            } else {
                messages.append(["role": t.role.rawValue, "content": t.text])
            }
        }
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": messages,
        ]
        var req = URLRequest(url: AnthropicProvider.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(AnthropicProvider.apiVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await proofURLSession.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var raw = Data()
            for try await b in bytes { raw.append(b) }
            let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "request failed"
            throw ProviderError.http(status, msg)
        }

        var text = ""
        var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "message_start":
                let u = (event["message"] as? [String: Any])?["usage"] as? [String: Any] ?? [:]
                input = u["input_tokens"] as? Int ?? 0
                cacheRead = u["cache_read_input_tokens"] as? Int ?? 0
                cacheWrite = u["cache_creation_input_tokens"] as? Int ?? 0
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let piece = delta["text"] as? String {
                    text += piece
                    let snapshot = text
                    await MainActor.run { onText(snapshot) }
                }
            case "message_delta":
                if let u = event["usage"] as? [String: Any] { output = u["output_tokens"] as? Int ?? output }
            case "error":
                let msg = ((event["error"] as? [String: Any])?["message"] as? String) ?? "stream error"
                throw ProviderError.badResponse(msg)
            default:
                break
            }
        }
        guard !text.isEmpty else { throw ProviderError.badResponse("empty answer") }
        return GeneratedText(text: text, usage: usageOnly(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite))
    }
}

/// OpenAI, OpenRouter, LM Studio, or Ollama with a vision model (llava, qwen2.5vl, gemma3…). Not streamed.
struct OpenAIVision: VisionGenerator {
    let baseURL: URL
    let apiKey: String?
    let model: String
    var displayName: String { model }

    func ask(system: String, image: Data, mediaType: String, turns: [VisionTurn], maxTokens: Int,
             onText: @escaping @MainActor (String) -> Void) async throws -> GeneratedText {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for (i, t) in turns.enumerated() {
            if i == 0 {
                messages.append(["role": "user", "content": [
                    ["type": "image_url", "image_url": ["url": "data:\(mediaType);base64,\(image.base64EncodedString())"]],
                    ["type": "text", "text": t.text],
                ]])
            } else {
                messages.append(["role": t.role.rawValue, "content": t.text])
            }
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = ["localhost", "127.0.0.1", "::1"].contains(baseURL.host ?? "") ? 180 : 90
        if let apiKey, !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "messages": messages])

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
        await MainActor.run { onText(text) }
        let u = json["usage"] as? [String: Any] ?? [:]
        return GeneratedText(text: text, usage: usageOnly(input: u["prompt_tokens"] as? Int ?? 0, output: u["completion_tokens"] as? Int ?? 0))
    }
}

extension AppSettings {
    /// The provider for Look, or nil with a reason.
    func makeVision() -> (VisionGenerator?, String?) {
        switch provider {
        case .anthropic:
            guard let key = apiKey(for: .anthropic) else { return (nil, missingProviderMessage) }
            return (AnthropicVision(apiKey: key, model: LookSettings.shared.resolvedModel(fallback: anthropicModel)), nil)
        case .openAICompatible:
            guard let url = URL(string: openAIBaseURL), !openAIModel.isEmpty else { return (nil, missingProviderMessage) }
            return (OpenAIVision(baseURL: url, apiKey: apiKey(for: .openAICompatible), model: openAIModel), nil)
        case .ollama:
            guard let url = URL(string: ollamaBaseURL), !ollamaModel.isEmpty else { return (nil, missingProviderMessage) }
            return (OpenAIVision(baseURL: url, apiKey: nil, model: ollamaModel), nil)
        case .appleOnDevice:
            return (nil, "Apple's on-device model can't read images. Pick Anthropic (or an endpoint with a vision model) in Settings → General.")
        }
    }

    var lookPrice: ModelPrice? {
        provider == .anthropic ? Pricing.anthropic(LookSettings.shared.resolvedModel(fallback: anthropicModel)) : price
    }
}
