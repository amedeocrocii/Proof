import Foundation
import Security
import CryptoKit

enum ProviderKind: String, CaseIterable, Identifiable {
    case anthropic
    case openAICompatible
    case ollama
    case appleOnDevice

    var id: String { rawValue }

    var label: String {
        switch self {
        case .anthropic: return "Anthropic Claude"
        case .openAICompatible: return "OpenAI-compatible endpoint"
        case .ollama: return "Ollama (local, offline)"
        case .appleOnDevice: return "Apple on-device model (offline)"
        }
    }

    /// Local providers cost nothing, send nothing off the Mac and ignore the monthly cap.
    var isLocal: Bool { self == .ollama || self == .appleOnDevice }

    /// Small on-device context windows get fewer paragraphs per request.
    var paragraphsPerRequest: Int {
        switch self {
        case .appleOnDevice: return 2
        case .ollama: return 4
        default: return 8
        }
    }
}

/// Non-secret settings live in UserDefaults. API keys live in the Keychain only.
@MainActor
final class AppSettings: ObservableObject {
    static let defaultAnthropicModel = "claude-haiku-5-5"   // fastest, cheapest current Claude model
    static let defaultStyleRules = """
    - No em dashes.
    - No filler or corporate/AI-sounding phrasing (e.g. "delve", "leverage", "I hope this email finds you well").
    - Keep it direct and understated.
    """

    /// Off by default: terminals, code editors, password managers, system settings.
    static let defaultDisabledApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "com.github.wez.wezterm", "co.zeit.hyper", "com.mitchellh.ghostty",
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.zed.Zed",
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "com.apple.keychainaccess",
        "com.apple.Passwords", "com.apple.systempreferences",
    ]

    /// Small enough to answer quickly on an M1: a 3B model on 8 GB, a 7B model on 16 GB+.
    static var recommendedOllamaModel: String {
        ProcessInfo.processInfo.physicalMemory >= 15 * 1_073_741_824 ? "qwen2.5:7b" : "llama3.2:3b"
    }

    private let d = UserDefaults.standard

    @Published var provider: ProviderKind { didSet { d.set(provider.rawValue, forKey: "provider") } }
    @Published var anthropicModel: String { didSet { d.set(anthropicModel, forKey: "anthropicModel") } }
    @Published var openAIBaseURL: String { didSet { d.set(openAIBaseURL, forKey: "openAIBaseURL") } }
    @Published var openAIModel: String { didSet { d.set(openAIModel, forKey: "openAIModel") } }
    @Published var customInputPrice: Double { didSet { d.set(customInputPrice, forKey: "customInputPrice") } }
    @Published var customOutputPrice: Double { didSet { d.set(customOutputPrice, forKey: "customOutputPrice") } }
    @Published var ollamaBaseURL: String { didSet { d.set(ollamaBaseURL, forKey: "ollamaBaseURL") } }
    @Published var ollamaModel: String { didSet { d.set(ollamaModel, forKey: "ollamaModel") } }
    @Published var debounceMs: Int { didSet { d.set(debounceMs, forKey: "debounceMs") } }
    @Published var maxPerParagraph: Int { didSet { d.set(maxPerParagraph, forKey: "maxPerParagraph") } }
    @Published var styleRules: String { didSet { d.set(styleRules, forKey: "styleRules") } }
    @Published var checkingEnabled: Bool { didSet { d.set(checkingEnabled, forKey: "checkingEnabled") } }
    @Published var monthlyCap: Double { didSet { d.set(monthlyCap, forKey: "monthlyCap") } }
    @Published var pausedUntil: Date? { didSet { d.set(pausedUntil, forKey: "pausedUntil") } }
    @Published var disabledApps: Set<String> { didSet { d.set(Array(disabledApps).sorted(), forKey: "disabledApps") } }
    @Published var toggleShortcut: Shortcut { didSet { save(toggleShortcut, "toggleShortcut") } }
    @Published var selectionShortcut: Shortcut { didSet { save(selectionShortcut, "selectionShortcut") } }

    private var keyCache: [String: String] = [:]

    init() {
        provider = ProviderKind(rawValue: d.string(forKey: "provider") ?? "") ?? .anthropic
        anthropicModel = d.string(forKey: "anthropicModel") ?? Self.defaultAnthropicModel
        openAIBaseURL = d.string(forKey: "openAIBaseURL") ?? "https://api.openai.com/v1"
        openAIModel = d.string(forKey: "openAIModel") ?? ""
        customInputPrice = d.double(forKey: "customInputPrice")
        customOutputPrice = d.double(forKey: "customOutputPrice")
        ollamaBaseURL = d.string(forKey: "ollamaBaseURL") ?? "http://localhost:11434/v1"
        ollamaModel = d.string(forKey: "ollamaModel") ?? Self.recommendedOllamaModel
        debounceMs = d.object(forKey: "debounceMs") as? Int ?? 800
        maxPerParagraph = d.object(forKey: "maxPerParagraph") as? Int ?? 3
        styleRules = d.string(forKey: "styleRules") ?? Self.defaultStyleRules
        checkingEnabled = d.object(forKey: "checkingEnabled") as? Bool ?? true
        monthlyCap = d.object(forKey: "monthlyCap") as? Double ?? 5
        pausedUntil = d.object(forKey: "pausedUntil") as? Date
        disabledApps = (d.stringArray(forKey: "disabledApps")).map(Set.init) ?? Self.defaultDisabledApps
        toggleShortcut = Self.load("toggleShortcut") ?? .toggleDefault
        selectionShortcut = Self.load("selectionShortcut") ?? .selectionDefault
        if let until = pausedUntil, until <= Date() { pausedUntil = nil }
    }

    // MARK: State

    var isPaused: Bool {
        guard let until = pausedUntil else { return false }
        return until > Date()
    }

    var capReached: Bool {
        !provider.isLocal && monthlyCap > 0 && UsageStore.shared.thisMonth.cost >= monthlyCap
    }

    /// Price used for cost tracking; nil (= free) for local providers.
    var price: ModelPrice? {
        switch provider {
        case .anthropic: return Pricing.anthropic(anthropicModel)
        case .openAICompatible:
            return customInputPrice > 0 || customOutputPrice > 0
                ? ModelPrice(input: customInputPrice, output: customOutputPrice) : nil
        case .ollama, .appleOnDevice: return nil
        }
    }

    // MARK: Keys

    func apiKey(for kind: ProviderKind) -> String? {
        let account = kind.rawValue
        if let cached = keyCache[account] { return cached.isEmpty ? nil : cached }
        let value = Keychain.get(account: account) ?? ""
        keyCache[account] = value
        return value.isEmpty ? nil : value
    }

    func setAPIKey(_ key: String, for kind: ProviderKind) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Keychain.set(trimmed.isEmpty ? nil : trimmed, account: kind.rawValue)
        keyCache[kind.rawValue] = trimmed
        objectWillChange.send()
    }

    /// Changes whenever a setting that affects results changes, so cached results
    /// from an older configuration are never reused.
    var resultFingerprint: String {
        let model: String
        switch provider {
        case .anthropic: model = anthropicModel
        case .openAICompatible: model = "\(openAIBaseURL)|\(openAIModel)"
        case .ollama: model = "\(ollamaBaseURL)|\(ollamaModel)"
        case .appleOnDevice: model = "apple"
        }
        let raw = "\(provider.rawValue)|\(model)|\(maxPerParagraph)|\(styleRules)|prompt-v2"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    func makeProvider() -> CheckProvider? {
        switch provider {
        case .anthropic:
            guard let key = apiKey(for: .anthropic) else { return nil }
            return AnthropicProvider(apiKey: key, model: anthropicModel)
        case .openAICompatible:
            guard let url = URL(string: openAIBaseURL), !openAIModel.isEmpty else { return nil }
            return OpenAICompatibleProvider(baseURL: url, apiKey: apiKey(for: .openAICompatible), model: openAIModel)
        case .ollama:
            guard let url = URL(string: ollamaBaseURL), !ollamaModel.isEmpty else { return nil }
            return OpenAICompatibleProvider(baseURL: url, apiKey: nil, model: ollamaModel)
        case .appleOnDevice:
            return AppleOnDevice.makeProvider()
        }
    }

    var missingProviderMessage: String {
        switch provider {
        case .anthropic: return "Add your Anthropic API key in Settings"
        case .openAICompatible: return "Set the endpoint URL and model in Settings"
        case .ollama: return "Set the Ollama model in Settings"
        case .appleOnDevice: return "Apple's on-device model isn't available: \(AppleOnDevice.statusText)"
        }
    }

    // MARK: Persistence helpers

    private func save(_ s: Shortcut, _ key: String) {
        if let data = try? JSONEncoder().encode(s) { d.set(data, forKey: key) }
    }

    private static func load(_ key: String) -> Shortcut? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Shortcut.self, from: data)
    }
}

enum Keychain {
    static let service = "app.proof.local"

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        add[kSecAttrLabel as String] = "Proof API key (\(account))"
        SecItemAdd(add as CFDictionary, nil)
    }
}
