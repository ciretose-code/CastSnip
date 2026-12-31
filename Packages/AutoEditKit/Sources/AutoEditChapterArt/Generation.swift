import Foundation
import Security

/// The text a generated chapter image is made from.
public struct ArtPrompt: Sendable, Equatable {
    public var chapterTitle: String
    public var topicHeading: String?
    public var articleDescription: String?
    /// Words in the image are avoided unless the user asks for them.
    public var allowText = false
    /// Extra direction from the user ("make it a cartoon", …).
    public var extra: String?
    /// The visual style (Settings → Chapter Art; `houseStyle` by default). Empty falls back to the house style.
    public var style: String
    /// The short style phrase for Image Playground. Nil or blank uses `housePlaygroundPrompt`.
    public var playgroundPrompt: String?

    public init(chapterTitle: String, topicHeading: String? = nil, articleDescription: String? = nil, allowText: Bool = false,
                extra: String? = nil, style: String = Self.houseStyle, playgroundPrompt: String? = nil) {
        self.chapterTitle = chapterTitle; self.topicHeading = topicHeading; self.articleDescription = articleDescription
        self.allowText = allowText; self.extra = extra; self.style = style
        self.playgroundPrompt = playgroundPrompt
    }

    /// House style for Mostly Security chapter art, taken from the show logo (white italic block letters
    /// on purple/green/amber/red diagonal stripes over charcoal #212121), so every chapter looks like one
    /// set. Its first sentence is the default short form Image Playground gets (`housePlaygroundPrompt`).
    public static let houseStyle = "Flat geometric vector poster art in deep purple, green, amber and red on charcoal. "
        + "One centred subject built from simple bold shapes with solid flat fills and thick uniform outlines, reading clearly at thumbnail size. "
        + "Palette only: purple #64349B, green #349B63, amber #FB9C04, red #C9412B and off-white #F2F0EA, "
        + "on a solid charcoal #212121 background with a few thin diagonal stripes in the palette colours behind the subject. "
        + "Avoid photorealism, 3D renders, neon glow, gradients, painterly texture and drop shadows."

    /// The style in use (the house style when the setting is empty).
    public var effectiveStyle: String { style.trimmed.isEmpty ? Self.houseStyle : style.trimmed }

    public var text: String {
        var parts = ["Create square 1:1 chapter art for a security and technology podcast segment titled \u{201C}\(chapterTitle.trimmed)\u{201D}."]
        if let h = topicHeading?.trimmed, !h.isEmpty, h.lowercased() != chapterTitle.trimmed.lowercased() { parts.append("Topic: \(h).") }
        if let d = articleDescription?.trimmed, !d.isEmpty { parts.append("The story: \(String(d.prefix(400)))") }
        parts.append(effectiveStyle)
        parts.append(allowText ? "Short text in the image is fine if it helps." : "Do not put any text, letters, words, captions or logos in the image.")
        if let e = extra?.trimmed, !e.isEmpty { parts.append(e) }
        return parts.joined(separator: " ")
    }
}

extension ArtPrompt {
    /// First line of the copied prompt: asks a chat app for exactly one square image.
    public static let chatPrefix = "Please generate a single square (1:1) image from this description."

    /// The prompt to paste into the Gemini app or ChatGPT: the same `text` the Generate button
    /// sends, after a line asking for one square image, then the article link if there is one.
    public func chatText(articleURL: String? = nil) -> String {
        var s = Self.chatPrefix + "\n\n" + text
        if let u = articleURL?.trimmed, !u.isEmpty { s += "\n\nArticle: \(u)" }
        return s
    }
}

extension ArtPrompt {
    /// The effective style's first sentence, at most 160 characters.
    public var styleSummary: String {
        let s = effectiveStyle
        let first = s.components(separatedBy: ". ").first ?? s
        let trimmed = first.hasSuffix(".") ? String(first.dropLast()) : first
        return String(trimmed.prefix(Self.playgroundPromptLimit)).trimmed
    }

    /// The default Image Playground prompt is the house style's first sentence.
    public static let housePlaygroundPrompt = ArtPrompt(chapterTitle: "").styleSummary

    /// Longest style phrase Image Playground is given.
    static let playgroundPromptLimit = 160

    /// Short text concepts for Image Playground include the chapter title, a distinct short topic heading,
    /// and up to 160 characters from `playgroundPrompt`, with `housePlaygroundPrompt` as the default.
    public var playgroundConcepts: [String] {
        var out = [chapterTitle.trimmed]
        if let h = topicHeading?.trimmed, !h.isEmpty, h.lowercased() != chapterTitle.trimmed.lowercased(), h.count <= 80 { out.append(h) }
        if let prompt = playgroundPrompt?.trimmed, !prompt.isEmpty {
            out.append(String(prompt.prefix(Self.playgroundPromptLimit)).trimmed)
        } else {
            out.append(Self.housePlaygroundPrompt)
        }
        return out.filter { !$0.isEmpty }
    }
}

extension ArtCandidate {
    /// An image made outside the API generators (Image Playground's sheet): squared like generated
    /// art, kept with its original, marked generated by `generator` ("imageplayground:illustration").
    public static func generated(_ data: Data, rank: Int, generator: String, prompt: String?,
                                 cropper: SquareCropper = SquareCropper()) throws -> ArtCandidate {
        guard let cg = ArtImage.decode(data) else { throw ImageDecodeError.undecodable }
        var c = cropper
        c.minimumSourceSide = 1
        let (jpeg, plan) = try c.square(cg, mode: .crop)
        return ArtCandidate(rank: rank, origin: .generated, pageURL: nil, imageURL: nil, source: nil, alt: nil,
                            width: cg.width, height: cg.height, originalExtension: ArtImage.fileExtension(data), plan: plan,
                            original: data, square: jpeg, generator: generator, prompt: prompt)
    }
}

extension ArtCandidate {
    /// The user's own image (dropped or pasted onto the strip), squared like generated art and kept
    /// with its original so it can be re-cropped.
    public static func dropped(_ data: Data, rank: Int, note: String? = nil, cropper: SquareCropper = SquareCropper()) throws -> ArtCandidate {
        guard let cg = ArtImage.decode(data) else { throw ImageDecodeError.undecodable }
        var c = cropper
        c.minimumSourceSide = 1
        let (jpeg, plan) = try c.square(cg, mode: .crop)
        return ArtCandidate(rank: rank, origin: .dropped, pageURL: nil, imageURL: nil, source: nil, alt: nil,
                            width: cg.width, height: cg.height, originalExtension: ArtImage.fileExtension(data), plan: plan,
                            original: data, square: jpeg, generator: note)
    }
}

extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

public enum ArtProvider: String, CaseIterable, Sendable, Codable {
    case gemini, openai

    public var displayName: String { self == .gemini ? "Google Gemini (Nano Banana)" : "OpenAI GPT Image" }
    /// Environment variable the CLI reads the key from.
    public var environmentKey: String { self == .gemini ? "GEMINI_API_KEY" : "OPENAI_API_KEY" }
    /// Keychain account under `ArtAPIKeys.service`.
    public var keychainAccount: String { rawValue }
}

public enum ArtGenerationError: Error, LocalizedError, Equatable {
    case missingKey(ArtProvider)
    case keychainReadFailed(ArtProvider, OSStatus)
    /// The provider declined the prompt or the result (safety/moderation).
    case refused(ArtProvider, String)
    /// HTTP error with the provider's message.
    case http(ArtProvider, Int, String)
    /// A response without an image (and the text it gave instead, if any).
    case noImage(ArtProvider, String?)
    case badResponse(ArtProvider, String)

    public var errorDescription: String? {
        switch self {
        case .missingKey(let p): "No \(p.displayName) API key. Add one in Settings (or set \(p.environmentKey) for the CLI)."
        case .keychainReadFailed(let p, let status): "Couldn't read the \(p.displayName) key from the Keychain (\(status)). Try again when the Keychain is accessible."
        case .refused(let p, let why): "\(p.displayName) declined to make this image: \(why)"
        case .http(let p, let code, let message): "\(p.displayName) error \(code): \(message)"
        case .noImage(let p, let text): "\(p.displayName) returned no image" + (text.map { ": \($0)" } ?? ".")
        case .badResponse(let p, let why): "\(p.displayName) sent an unexpected response (\(why))."
        }
    }
}

public struct GeneratedArt: Sendable {
    public var data: Data
    public var mimeType: String
    public var model: String
    public var provider: ArtProvider
    public init(data: Data, mimeType: String, model: String, provider: ArtProvider) {
        self.data = data; self.mimeType = mimeType; self.model = model; self.provider = provider
    }
}

public protocol ChapterArtGenerator: Sendable {
    var provider: ArtProvider { get }
    var model: String { get }
    func generate(_ prompt: ArtPrompt) async throws -> GeneratedArt
}

// MARK: - Google Gemini image ("Nano Banana") via the Interactions API

/// Docs: https://ai.google.dev/gemini-api/docs/image-generation (now served at aistudio.google.com/docs/image-generation)
/// and the Interactions API reference https://ai.google.dev/api/interactions-api.
/// `POST https://generativelanguage.googleapis.com/v1beta/interactions`, header `x-goog-api-key`,
/// body `{model, input, response_format: {type: "image", aspect_ratio: "1:1", image_size: "1K"}}`;
/// the image comes back base64 in `steps[].content[]` blocks of `type: "image"`.
public struct GeminiImageGenerator: ChapterArtGenerator {
    public static let defaultModel = "gemini-nano-banana-2.1"
    public static let models = ["gemini-nano-banana-2.1", "gemini-3.1-flash-image", "gemini-3.1-flash-lite-image",
                                "gemini-3-pro-image", "gemini-2.5-flash-image"]
    public static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!

    public let provider = ArtProvider.gemini
    public var model: String
    var apiKey: String
    var http: any HTTPFetching
    /// "1K" (~1024 px) or "2K"; uppercase per the docs.
    public var imageSize = "1K"

    public init(apiKey: String, model: String = Self.defaultModel, http: any HTTPFetching = PoliteFetcher(cacheDirectory: nil)) {
        self.apiKey = apiKey; self.model = model; self.http = http
    }

    public func generate(_ prompt: ArtPrompt) async throws -> GeneratedArt {
        guard !apiKey.isEmpty else { throw ArtGenerationError.missingKey(provider) }
        let body: [String: Any] = ["model": model, "input": prompt.text,
                                   "response_format": ["type": "image", "aspect_ratio": "1:1", "image_size": imageSize]]
        let (data, response) = try await http.post(Self.endpoint, headers: ["x-goog-api-key": apiKey, "Content-Type": "application/json"],
                                                   body: try JSONSerialization.data(withJSONObject: body))
        return try Self.parse(data, status: response.statusCode, model: model)
    }

    static func parse(_ data: Data, status: Int, model: String) throws -> GeneratedArt {
        let p = ArtProvider.gemini
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(status) else {
            let err = json?["error"] as? [String: Any]
            let message = (err?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            // Account / key problems ("API key blocked", billing) are HTTP errors with advice, not content refusals.
            if KeyChecker.classify(p, status: status, message: message, code: (err?["code"] as? String) ?? "",
                                   reasons: KeyChecker.reasons(err)) == .unexpected, isSafety(message) {
                throw ArtGenerationError.refused(p, message)
            }
            throw ArtGenerationError.http(p, status, message)
        }
        guard let json else { throw ArtGenerationError.badResponse(p, "not JSON") }
        let errors = (json["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        let state = json["status"] as? String
        var texts: [String] = []
        for step in json["steps"] as? [[String: Any]] ?? [] {
            for block in step["content"] as? [[String: Any]] ?? [] {
                if (block["type"] as? String) == "image", let b64 = block["data"] as? String, let bytes = Data(base64Encoded: b64) {
                    return GeneratedArt(data: bytes, mimeType: block["mime_type"] as? String ?? "image/png", model: model, provider: p)
                }
                if (block["type"] as? String) == "text", let t = block["text"] as? String { texts.append(t) }
            }
        }
        if let img = json["output_image"] as? [String: Any], let b64 = img["data"] as? String, let bytes = Data(base64Encoded: b64) {
            return GeneratedArt(data: bytes, mimeType: img["mime_type"] as? String ?? "image/png", model: model, provider: p)
        }
        let said = (errors + texts).joined(separator: " ").trimmed
        if state == "failed" || !errors.isEmpty {
            if isSafety(said) { throw ArtGenerationError.refused(p, said) }
            throw ArtGenerationError.badResponse(p, said.isEmpty ? "status \(state ?? "unknown")" : said)
        }
        // Completed without an image: the model answered in words, usually a refusal.
        throw ArtGenerationError.noImage(p, said.isEmpty ? nil : String(said.prefix(300)))
    }

    static func isSafety(_ s: String) -> Bool {
        let l = s.lowercased()
        return ["safety", "prohibited", "responsible ai", "content policy", "harmful", "blocked for"].contains { l.contains($0) }
    }
}

// MARK: - OpenAI GPT Image

/// Docs: https://platform.openai.com/docs/api-reference/images/create (now developers.openai.com/api/reference/resources/images).
/// `POST https://api.openai.com/v1/images/generations`, `Authorization: Bearer`, body
/// `{model, prompt, size: "1024x1024", quality, output_format: "jpeg", n: 1}`; `data[0].b64_json`.
/// Moderation blocks come back as HTTP 400 with `error.code == "moderation_blocked"`.
public struct OpenAIImageGenerator: ChapterArtGenerator {
    public static let defaultModel = "gpt-image-2.6-flare"
    public static let models = ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2.5-flare", "gpt-image-2.5-sunburst",
                                "gpt-image-2", "gpt-image-1.5", "gpt-image-1-mini"]
    public static let endpoint = URL(string: "https://api.openai.com/v1/images/generations")!

    public let provider = ArtProvider.openai
    public var model: String
    var apiKey: String
    var http: any HTTPFetching
    public var quality = "medium"

    public init(apiKey: String, model: String = Self.defaultModel, http: any HTTPFetching = PoliteFetcher(cacheDirectory: nil)) {
        self.apiKey = apiKey; self.model = model; self.http = http
    }

    public func generate(_ prompt: ArtPrompt) async throws -> GeneratedArt {
        guard !apiKey.isEmpty else { throw ArtGenerationError.missingKey(provider) }
        let body: [String: Any] = ["model": model, "prompt": prompt.text, "size": "1024x1024", "quality": quality,
                                   "output_format": "jpeg", "n": 1]
        let (data, response) = try await http.post(Self.endpoint, headers: ["Authorization": "Bearer \(apiKey)", "Content-Type": "application/json"],
                                                   body: try JSONSerialization.data(withJSONObject: body))
        return try Self.parse(data, status: response.statusCode, model: model)
    }

    static func parse(_ data: Data, status: Int, model: String) throws -> GeneratedArt {
        let p = ArtProvider.openai
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(status) else {
            let err = json?["error"] as? [String: Any]
            let message = (err?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            let code = (err?["code"] as? String) ?? ""
            if code == "moderation_blocked" || code == "content_policy_violation" || message.lowercased().contains("safety system") {
                throw ArtGenerationError.refused(p, message)
            }
            throw ArtGenerationError.http(p, status, message)
        }
        guard let json else { throw ArtGenerationError.badResponse(p, "not JSON") }
        guard let first = (json["data"] as? [[String: Any]])?.first else { throw ArtGenerationError.noImage(p, nil) }
        guard let b64 = first["b64_json"] as? String, let bytes = Data(base64Encoded: b64) else {
            throw ArtGenerationError.badResponse(p, "no b64_json")
        }
        let format = (json["output_format"] as? String) ?? "jpeg"
        return GeneratedArt(data: bytes, mimeType: "image/\(format)", model: model, provider: p)
    }
}

// MARK: - Keys

/// Where API keys live: the login Keychain (entered in Settings) for the app; the environment for the CLI.
/// Keys are never written to files or logs.
public enum ArtAPIKeys {
    public static let service = "AutoEditChapterArt"

    public static func key(for provider: ArtProvider, environment: [String: String] = ProcessInfo.processInfo.environment,
                           useKeychain: Bool = true) -> String? {
        if let k = environment[provider.environmentKey]?.trimmed, !k.isEmpty { return k }
        return useKeychain ? keychainKey(for: provider) : nil
    }

    public static func keychainKey(for provider: ArtProvider) -> String? {
        try? decodeKeychainKey(for: provider, result: keychainLookup(for: provider))
    }

    private static func keychainLookup(for provider: ArtProvider) -> (status: OSStatus, data: Data?) {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecAttrAccount: provider.keychainAccount, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status, out as? Data)
    }

    private static func decodeKeychainKey(for provider: ArtProvider, result: (status: OSStatus, data: Data?)) throws -> String? {
        if result.status == errSecItemNotFound { return nil }
        guard result.status == errSecSuccess else { throw ArtGenerationError.keychainReadFailed(provider, result.status) }
        guard let data = result.data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw ArtGenerationError.keychainReadFailed(provider, errSecDecode)
        }
        return key
    }

    /// Store (or with `nil`, delete) a key. Returns the Security status.
    @discardableResult
    public static func setKeychainKey(_ key: String?, for provider: ArtProvider) -> OSStatus {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: provider.keychainAccount]
        guard let key = key?.trimmed, !key.isEmpty else {
            let status = SecItemDelete(base as CFDictionary)
            return status == errSecItemNotFound ? errSecSuccess : status
        }
        let label = "Chapter art: \(provider.displayName)"
        // Update in place so a failed write never destroys the key that was already saved.
        let updated = SecItemUpdate(base as CFDictionary, [kSecValueData: Data(key.utf8), kSecAttrLabel: label] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        var add = base
        add[kSecValueData] = Data(key.utf8)
        add[kSecAttrLabel] = label
        return SecItemAdd(add as CFDictionary, nil)
    }

    public static func generator(_ provider: ArtProvider, model: String? = nil, key: String? = nil,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) throws -> any ChapterArtGenerator {
        try generator(provider, model: model, key: key, environment: environment, keychainLookup: Self.keychainLookup(for:))
    }

    static func generator(_ provider: ArtProvider, model: String? = nil, key: String? = nil, environment: [String: String],
                          keychainLookup: (ArtProvider) -> (status: OSStatus, data: Data?)) throws -> any ChapterArtGenerator {
        let k = try key ?? Self.key(for: provider, environment: environment, useKeychain: false)
            ?? decodeKeychainKey(for: provider, result: keychainLookup(provider))
        guard let k else { throw ArtGenerationError.missingKey(provider) }
        switch provider {
        case .gemini: return GeminiImageGenerator(apiKey: k, model: model ?? GeminiImageGenerator.defaultModel)
        case .openai: return OpenAIImageGenerator(apiKey: k, model: model ?? OpenAIImageGenerator.defaultModel)
        }
    }
}

extension ChapterArtGenerator {
    /// Generate and square the result into a candidate marked as generated.
    public func candidate(_ prompt: ArtPrompt, rank: Int, cropper: SquareCropper = SquareCropper()) async throws -> ArtCandidate {
        let art = try await generate(prompt)
        guard let cg = ArtImage.decode(art.data) else { throw ArtGenerationError.badResponse(provider, "undecodable image") }
        var c = cropper
        c.minimumSourceSide = 1
        let (jpeg, plan) = try await c.square(cg, mode: .crop)
        return ArtCandidate(rank: rank, origin: .generated, pageURL: nil, imageURL: nil, source: nil, alt: nil,
                            width: cg.width, height: cg.height, originalExtension: ArtImage.fileExtension(art.data), plan: plan,
                            original: art.data, square: jpeg, generator: "\(provider.rawValue):\(art.model)", prompt: prompt.text)
    }
}
