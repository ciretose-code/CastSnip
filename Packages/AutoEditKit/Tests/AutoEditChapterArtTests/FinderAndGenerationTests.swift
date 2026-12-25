import CoreGraphics
import Foundation
import Security
import Testing
@testable import AutoEditChapterArt

extension ImageAnalysisTests {
/// Everything runs against `FakeWeb`: no network, no keys, no Keychain.
struct ChapterArtFinderTests {
    @Test(.timeLimit(.minutes(2))) func ranksPrimaryLeadThenSecondaryLeadThenTheRest() async {
        let web = FakeWeb()
        web.html("https://a.example/story", """
            <html><head><meta property="og:image" content="https://a.example/hero.png"><meta property="og:description" content="About the story."></head>
            <body><article><img src="/inline.png" width="1200" height="800"><img src="/tiny.png" width="900" height="600"><img src="/hero-copy.png" width="1200" height="800"></article></body></html>
            """)
        web.html("https://b.example/other", "<html><body><main><img src=\"/b1.png\" width=\"1000\" height=\"800\"><img src=\"/b2.png\" width=\"1000\" height=\"800\"></main></body></html>")
        web.statuses["https://c.example/broken"] = 403
        let hero = TestImages.make(width: 1400, height: 900, subject: CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.5), seed: 1)
        web.image("https://a.example/hero.png", hero)
        web.image("https://a.example/hero-copy.png", hero)   // same picture again: deduplicated
        web.image("https://a.example/inline.png", TestImages.make(width: 1200, height: 800, seed: 2, hue: 0.9))
        web.image("https://a.example/tiny.png", TestImages.make(width: 200, height: 150, seed: 3))   // too small once downloaded
        web.image("https://b.example/b1.png", TestImages.make(width: 1000, height: 800, subject: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), seed: 4))
        web.image("https://b.example/b2.png", TestImages.make(width: 1000, height: 800, subject: CGRect(x: 0.6, y: 0.6, width: 0.3, height: 0.3), seed: 5))

        let finder = ChapterArtFinder(fetcher: web)
        let r = await finder.candidates(primary: URL(string: "https://a.example/story")!,
                                        secondary: [URL(string: "https://b.example/other")!, URL(string: "https://c.example/broken")!], limit: 6)
        #expect(r.candidates.map { $0.imageURL?.lastPathComponent ?? "" } == ["hero.png", "b1.png", "inline.png", "b2.png"])
        #expect(r.candidates.map(\.origin) == [.primary, .secondary, .primary, .secondary])
        #expect(r.candidates.map(\.rank) == [1, 2, 3, 4])
        #expect(r.description == "About the story.")
        #expect(r.pages.first { $0.url.host == "c.example" }?.error?.contains("403") == true)
        for c in r.candidates {
            let sq = ArtImage.decode(c.square)
            #expect(sq?.width == sq?.height)
            #expect(!c.original.isEmpty && c.originalExtension == "png")
        }
    }

    @Test(.timeLimit(.minutes(2))) func directImageLinkAndWritingFiles() async throws {
        let web = FakeWeb()
        web.image("https://img.example/photo.png", TestImages.make(width: 900, height: 700, seed: 8))
        let r = await ChapterArtFinder(fetcher: web).candidates(primary: URL(string: "https://img.example/photo.png")!, limit: 3)
        #expect(r.candidates.count == 1)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autoart-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let sq = try r.candidates[0].write(to: dir)
        #expect(sq.lastPathComponent == "01-square.jpg")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("01-original.png").path))
        let json = try JSONEncoder().encode(r.candidates)
        #expect(String(decoding: json, as: UTF8.self).contains("\"rank\":1"))
        #expect(!String(decoding: json, as: UTF8.self).contains("\"square\""))   // image bytes stay out of the JSON
    }

    @Test(.timeLimit(.minutes(1))) func cacheServesRepeatsAndPrunes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autoart-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = PoliteFetcher(cacheDirectory: dir, cacheLimit: 10)
        let url = URL(string: "https://example.com/x")!
        let c = try #require(f.cacheURL(for: url))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("cached body".utf8).write(to: c)
        try JSONEncoder().encode(PoliteFetcher.CachedMeta(status: 200, contentType: "text/html", url: url.absoluteString))
            .write(to: c.appendingPathExtension("json"))
        let (data, response) = try await f.get(url, accept: "*/*")   // served from disk: no network
        #expect(String(decoding: data, as: UTF8.self) == "cached body")
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "text/html")
        f.pruneCache()
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).count < 2)
    }
}

struct GenerationTests {
    let prompt = ArtPrompt(chapterTitle: "Tailworm", topicHeading: "Tailscale worm fixes", articleDescription: "A worm spread between tailnets.")

    @Test(.timeLimit(.minutes(1))) func promptCarriesTitleTopicDescriptionAndStyle() {
        let t = prompt.text
        #expect(t.contains("Tailworm") && t.contains("Tailscale worm fixes") && t.contains("A worm spread between tailnets."))
        #expect(t.contains("square 1:1"))
        #expect(t.contains("Do not put any text"))
        #expect(ArtPrompt(chapterTitle: "X", allowText: true).text.contains("Short text in the image is fine"))
        #expect(!ArtPrompt(chapterTitle: "Same", topicHeading: "same").text.contains("Topic:"))
    }

    static func pngBase64() -> String { TestImages.png(TestImages.make(width: 1024, height: 1024, seed: 3)).base64EncodedString() }

    @Test(.timeLimit(.minutes(1))) func geminiRequestAndImage() async throws {
        let web = FakeWeb()
        web.postResponse = (200, Data("""
            {"id":"i1","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Here you go"},{"type":"image","mime_type":"image/png","data":"\(Self.pngBase64())"}]}]}
            """.utf8))
        let g = GeminiImageGenerator(apiKey: "test-key-123", http: web)
        let c = try await g.candidate(prompt, rank: 3)
        #expect(c.origin == .generated && c.rank == 3 && c.generator == "gemini:\(GeminiImageGenerator.defaultModel)")
        #expect(ArtImage.decode(c.square)?.width == 1024)
        let post = try #require(web.posts.first)
        #expect(post.url == GeminiImageGenerator.endpoint)
        #expect(post.headers["x-goog-api-key"] == "test-key-123")
        let body = try #require(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
        #expect(body["model"] as? String == "gemini-nano-banana-2.1")
        #expect((body["input"] as? String)?.contains("Tailworm") == true)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "image" && format["aspect_ratio"] as? String == "1:1" && format["image_size"] as? String == "1K")
        #expect(!(c.prompt ?? "").contains("test-key-123"))
    }

    @Test(.timeLimit(.minutes(1))) func geminiRefusalsAndErrorsSurface() async {
        let web = FakeWeb()
        let g = GeminiImageGenerator(apiKey: "k", http: web)
        web.postResponse = (200, Data(#"{"id":"i","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"I can't create that image."}]}]}"#.utf8))
        await #expect(throws: ArtGenerationError.noImage(.gemini, "I can't create that image.")) { try await g.generate(prompt) }
        web.postResponse = (400, Data(#"{"error":{"code":400,"message":"The prompt was blocked for safety reasons.","status":"INVALID_ARGUMENT"}}"#.utf8))
        await #expect(throws: ArtGenerationError.refused(.gemini, "The prompt was blocked for safety reasons.")) { try await g.generate(prompt) }
        web.postResponse = (403, Data(#"{"error":{"code":403,"message":"API key not valid.","status":"PERMISSION_DENIED"}}"#.utf8))
        await #expect(throws: ArtGenerationError.http(.gemini, 403, "API key not valid.")) { try await g.generate(prompt) }
        web.postResponse = (403, Data(#"{"error":{"code":403,"message":"Your API key is blocked by project policy.","status":"PERMISSION_DENIED"}}"#.utf8))
        await #expect(throws: ArtGenerationError.http(.gemini, 403, "Your API key is blocked by project policy.")) { try await g.generate(prompt) }
        do {
            _ = try await g.generate(prompt)
            Issue.record("expected an error")
        } catch let e as ArtGenerationError {
            #expect(e.advice != nil, "account/key errors keep their advice")
        } catch { Issue.record("unexpected error \(error)") }
        // Structured reasons count even when the message reads like a safety refusal.
        web.postResponse = (400, Data(#"{"error":{"code":400,"message":"Request blocked by policy check.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8))
        await #expect(throws: ArtGenerationError.http(.gemini, 400, "Request blocked by policy check.")) { try await g.generate(prompt) }
        web.postResponse = (200, Data(#"{"id":"i","status":"failed","steps":[],"errors":[{"code":"x","message":"Internal failure"}]}"#.utf8))
        await #expect(throws: ArtGenerationError.badResponse(.gemini, "Internal failure")) { try await g.generate(prompt) }
        await #expect(throws: ArtGenerationError.missingKey(.gemini)) { try await GeminiImageGenerator(apiKey: "", http: web).generate(prompt) }
    }

    @Test(.timeLimit(.minutes(1))) func openAIRequestImageAndModeration() async throws {
        let web = FakeWeb()
        web.postResponse = (200, Data(#"{"created":1,"data":[{"b64_json":"\#(Self.pngBase64())"}],"output_format":"png"}"#.utf8))
        let o = OpenAIImageGenerator(apiKey: "sk-test", http: web)
        let art = try await o.generate(prompt)
        #expect(art.provider == .openai && art.model == "gpt-image-2.6-flare" && art.mimeType == "image/png")
        let post = try #require(web.posts.first)
        #expect(post.url.absoluteString == "https://api.openai.com/v1/images/generations")
        #expect(post.headers["Authorization"] == "Bearer sk-test")
        let body = try #require(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
        #expect(body["size"] as? String == "1024x1024" && body["output_format"] as? String == "jpeg" && body["n"] as? Int == 1)

        web.postResponse = (400, Data(#"{"error":{"message":"Your request was rejected by the safety system.","type":"image_generation_user_error","code":"moderation_blocked"}}"#.utf8))
        await #expect(throws: ArtGenerationError.refused(.openai, "Your request was rejected by the safety system.")) { try await o.generate(prompt) }
        web.postResponse = (401, Data(#"{"error":{"message":"Incorrect API key provided.","type":"invalid_request_error","code":"invalid_api_key"}}"#.utf8))
        await #expect(throws: ArtGenerationError.http(.openai, 401, "Incorrect API key provided.")) { try await o.generate(prompt) }
        web.postResponse = (200, Data(#"{"created":1,"data":[]}"#.utf8))
        await #expect(throws: ArtGenerationError.noImage(.openai, nil)) { try await o.generate(prompt) }
    }

    @Test(.timeLimit(.minutes(1))) func keysComeFromTheEnvironmentForTheCLI() throws {
        #expect(ArtAPIKeys.key(for: .gemini, environment: ["GEMINI_API_KEY": " g-key \n"], useKeychain: false) == "g-key")
        #expect(ArtAPIKeys.key(for: .openai, environment: [:], useKeychain: false) == nil)
        let e = ArtGenerationError.missingKey(.openai).errorDescription ?? ""
        #expect(e.contains("OPENAI_API_KEY") && e.contains("Settings"))
    }

    @Test(arguments: [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecDecode])
    func generatorDistinguishesKeychainReadFailuresFromMissingKeys(_ status: OSStatus) throws {
        try #require(status != errSecItemNotFound && status != errSecSuccess)
        #expect(throws: ArtGenerationError.keychainReadFailed(.gemini, status)) {
            try ArtAPIKeys.generator(.gemini, environment: [:], keychainLookup: { _ in (status, nil) })
        }
        #expect(throws: ArtGenerationError.missingKey(.gemini)) {
            try ArtAPIKeys.generator(.gemini, environment: [:], keychainLookup: { _ in (errSecItemNotFound, nil) })
        }
        #expect(throws: ArtGenerationError.keychainReadFailed(.gemini, errSecDecode)) {
            try ArtAPIKeys.generator(.gemini, environment: [:], keychainLookup: { _ in (errSecSuccess, nil) })
        }
        let recovered = try ArtAPIKeys.generator(.gemini, environment: [:], keychainLookup: { _ in (errSecSuccess, Data("test-key".utf8)) })
        #expect(recovered.provider == .gemini)
    }
}
}   // ImageAnalysisTests
