import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple's on-device model (Apple Intelligence). Free, offline, nothing leaves the Mac.
enum AppleOnDevice {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    static var statusText: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "Available"
            case .unavailable(let reason):
                return "Not available (\(String(describing: reason)))"
            @unknown default:
                return "Not available"
            }
        }
        #endif
        return "Needs macOS 26 with Apple Intelligence"
    }

    static func makeProvider() -> CheckProvider? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable { return AppleProvider() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
struct AppleProvider: CheckProvider {
    var displayName: String { "Apple on-device model" }

    func check(_ request: CheckRequest) async throws -> CheckResult {
        let instructions = Prompt.system(maxPerParagraph: request.maxPerParagraph, styleRules: request.styleRules)
            + Prompt.jsonOutputInstruction
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: Prompt.user(request.paragraphs))
        let cleaned = Prompt.stripCodeFence(response.content)
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) as? [String: Any] else {
            throw ProviderError.badResponse("on-device model didn't return JSON")
        }
        return CheckResult(issues: Prompt.parseIssues(obj["issues"] ?? obj),
                           inputTokens: 0, outputTokens: 0,
                           rawPreview: String(cleaned.prefix(400)))
    }
}
#endif
