import Foundation

// Getting and checking an image-generation API key: where to get one, what the provider needs
// before it will make images, which provider a pasted key belongs to, and a cheap authenticated
// call (read the configured model) that proves the key works without generating anything.
//
// Provider requirements (checked against the official docs, 2026-11-28):
// - Gemini: keys are created at https://aistudio.google.com/apikey
//   (https://ai.google.dev/gemini-api/docs/api-key). Image models such as Nano Banana have no
//   free tier ("Not available" in https://ai.google.dev/gemini-api/docs/pricing); the paid tier
//   means linking a billing account and prepaying at least $5
//   (https://ai.google.dev/gemini-api/docs/billing).
// - OpenAI: keys are created at https://platform.openai.com/api-keys. API billing is separate from
//   a ChatGPT subscription (https://help.openai.com/en/articles/9039756), and GPT Image models
//   may need API Organization Verification first
//   (https://developers.openai.com/api/docs/guides/image-generation,
//   https://help.openai.com/en/articles/10910291-api-organization-verification).

extension ArtProvider {
    /// Where to create a key.
    public var keyPageURL: URL {
        switch self {
        case .gemini: URL(string: "https://aistudio.google.com/apikey")!
        case .openai: URL(string: "https://platform.openai.com/api-keys")!
        }
    }

    /// Where billing / account setup for image generation happens.
    public var billingURL: URL {
        switch self {
        case .gemini: URL(string: "https://aistudio.google.com/projects")!
        case .openai: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!
        }
    }

    /// Where OpenAI's organization verification is done (nil for Gemini).
    public var verificationURL: URL? {
        self == .openai ? URL(string: "https://platform.openai.com/settings/organization/general") : nil
    }

    /// One line on what the account needs before the Generate button works.
    public var keyRequirements: String {
        switch self {
        case .gemini:
            "Image models aren't on Gemini's free tier: link a billing account to the key's project and prepay (minimum $5) in AI Studio."
        case .openai:
            "Needs API credit (billed separately from ChatGPT) and, for GPT Image models, Organization Verification (a government ID) in the OpenAI console."
        }
    }

    /// The provider a key belongs to, by its shape (OpenAI keys start "sk-", Google API keys "AIza").
    public static func detect(key: String) -> ArtProvider? {
        let k = ArtAPIKeys.clean(key)
        if k.hasPrefix("sk-") { return .openai }
        if k.hasPrefix("AIza") { return .gemini }
        return nil
    }
}

extension ArtAPIKeys {
    /// A pasted key without surrounding whitespace, quotes, or a `NAME=` / `Bearer ` prefix.
    public static func clean(_ key: String) -> String {
        var k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let eq = k.firstIndex(of: "="), k[..<eq].allSatisfy({ $0.isUppercase || $0 == "_" }) { k = String(k[k.index(after: eq)...]) }
        if k.lowercased().hasPrefix("bearer ") { k = String(k.dropFirst(7)) }
        return k.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
    }

    /// A key for display: only its last 4 characters ("…AbCd"). Never show or log a whole key.
    public static func masked(_ key: String) -> String {
        let k = clean(key)
        return k.count <= 4 ? "…" : "…" + String(k.suffix(4))
    }

    /// Check `key` (or the stored key) against `provider` with one cheap read of `model`.
    public static func test(_ provider: ArtProvider, model: String? = nil, key: String? = nil,
                            transport: any KeyCheckTransport = URLSessionKeyCheckTransport()) async -> KeyCheckResult {
        let m = model ?? (provider == .gemini ? GeminiImageGenerator.defaultModel : OpenAIImageGenerator.defaultModel)
        guard let k = (key.map(clean) ?? Self.key(for: provider)), !k.isEmpty else {
            return KeyCheckResult(provider: provider, model: m, outcome: .problem(.missingKey), detail: nil)
        }
        return await KeyChecker.check(provider, key: k, model: m, transport: transport)
    }
}

/// The network seam for key checks (an authenticated GET); tests pass a fake.
public protocol KeyCheckTransport: Sendable {
    /// Send `request`; returns the body and response whatever the status. Throws on transport errors.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionKeyCheckTransport: KeyCheckTransport {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.urlCache = nil
        let (data, response) = try await URLSession(configuration: config).data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.notHTTP(request.url!) }
        return (data, http)
    }
}

public enum KeyProblem: String, Sendable, Equatable, CaseIterable {
    case missingKey, invalidKey, billing, verification, modelUnavailable, rateLimited, network, unexpected
}

public struct KeyCheckResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable { case works, problem(KeyProblem) }
    public var provider: ArtProvider
    public var model: String
    public var outcome: Outcome
    /// The provider's own message (never contains the key).
    public var detail: String?

    public var isOK: Bool { outcome == .works }

    /// Plain advice for Settings.
    public var message: String {
        switch outcome {
        case .works:
            switch provider {
            case .gemini: "Key works; \(model) is available. Generating also needs the paid tier (billing linked and prepaid)."
            case .openai: "Key works; \(model) is available. Generating also needs API credit and, if asked, organization verification."
            }
        case .problem(let p): Self.advice(p, provider: provider, model: model)
        }
    }

    static func advice(_ p: KeyProblem, provider: ArtProvider, model: String) -> String {
        switch p {
        case .missingKey: "No key yet. Get one, then paste it here."
        case .invalidKey:
            "The key wasn't accepted. Copy it again from \(provider.keyPageURL.host ?? "the key page") (a deleted or mistyped key fails this way)."
        case .billing:
            provider == .gemini
                ? "The key works but the project has no paid tier: link billing and prepay in AI Studio (image models aren't free)."
                : "The key works but the account has no API credit: add credit in OpenAI's Billing settings (ChatGPT plans don't include it)."
        case .verification:
            "OpenAI requires Organization Verification before GPT Image models: Settings → Organization → General → Verify Organization."
        case .modelUnavailable:
            provider == .openai
                ? "\(model) isn't available to this key. GPT Image models usually need Organization Verification; or pick another model."
                : "\(model) isn't available to this key. Pick another model, or check the project in AI Studio."
        case .rateLimited: "The provider is rate-limiting this key right now. Try again in a minute."
        case .network: "Couldn't reach \(provider == .gemini ? "Google" : "OpenAI"). Check the internet connection and try again."
        case .unexpected: "Unexpected answer from the provider."
        }
    }
}

enum KeyChecker {
    static func request(_ provider: ArtProvider, key: String, model: String) -> URLRequest {
        let id = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        var r: URLRequest
        switch provider {
        case .gemini:
            // models.get: GET /v1beta/models/{model} (https://ai.google.dev/api/models)
            r = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(id)")!)
            r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        case .openai:
            // models.retrieve: GET /v1/models/{model}
            r = URLRequest(url: URL(string: "https://api.openai.com/v1/models/\(id)")!)
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        r.httpMethod = "GET"
        r.timeoutInterval = 15
        return r
    }

    static func check(_ provider: ArtProvider, key: String, model: String, transport: any KeyCheckTransport) async -> KeyCheckResult {
        do {
            let (data, response) = try await transport.send(request(provider, key: key, model: model))
            return interpret(provider, status: response.statusCode, data: data, model: model)
        } catch {
            return KeyCheckResult(provider: provider, model: model, outcome: .problem(.network), detail: nil)
        }
    }

    /// Map a provider response (key check or generation) to an outcome.
    static func interpret(_ provider: ArtProvider, status: Int, data: Data, model: String) -> KeyCheckResult {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let err = json?["error"] as? [String: Any]
        let message = (err?["message"] as? String) ?? (status >= 300 ? String(decoding: data.prefix(300), as: UTF8.self) : nil)
        func r(_ o: KeyCheckResult.Outcome) -> KeyCheckResult { KeyCheckResult(provider: provider, model: model, outcome: o, detail: message) }
        if (200..<300).contains(status) { return r(.works) }
        return r(.problem(classify(provider, status: status, message: message ?? "",
                                   code: (err?["code"] as? String) ?? "", reasons: reasons(err))))
    }

    static func classify(_ provider: ArtProvider, status: Int, message: String, code: String = "", reasons: [String] = []) -> KeyProblem {
        let m = message.lowercased(), c = code.lowercased(), rs = reasons.map { $0.uppercased() }
        switch provider {
        case .gemini:
            if rs.contains("API_KEY_INVALID") || m.contains("api key not valid") || m.contains("api key expired") { return .invalidKey }
            if m.contains("billing") || m.contains("prepay") || m.contains("credit balance") || m.contains("free tier")
                || m.contains("paid tier") || rs.contains("BILLING_DISABLED") { return .billing }
            if status == 404 || m.contains("is not found") || m.contains("not supported") { return .modelUnavailable }
            if status == 429 { return m.contains("limit: 0") ? .billing : .rateLimited }
            if status == 401 || status == 403 { return .invalidKey }
        case .openai:
            if c == "invalid_api_key" || status == 401 || m.contains("incorrect api key") { return .invalidKey }
            if m.contains("verif") { return .verification }
            if c == "insufficient_quota" || c == "billing_hard_limit_reached" || m.contains("exceeded your current quota")
                || m.contains("billing") { return .billing }
            if c == "model_not_found" || status == 404 || m.contains("does not have access to model") { return .modelUnavailable }
            if status == 429 { return .rateLimited }
            // A bare 403 (unsupported region, scoped key) is not necessarily verification: it falls through to .unexpected.
        }
        return .unexpected
    }

    static func reasons(_ err: [String: Any]?) -> [String] {
        ((err?["details"] as? [[String: Any]]) ?? []).compactMap { $0["reason"] as? String }
            + ((err?["status"] as? String).map { [$0] } ?? [])
    }
}

extension ArtGenerationError {
    /// What to do about a generation failure, in the same terms as Test Key (nil when it isn't an account problem).
    public var advice: String? {
        guard case .http(let p, let status, let message) = self else { return nil }
        let problem = KeyChecker.classify(p, status: status, message: message)
        guard problem != .unexpected else { return nil }
        return KeyCheckResult.advice(problem, provider: p, model: "This model")
    }
}
