import Foundation
import Testing
@testable import AutoEditChapterArt

/// Canned provider answers for key checks; records the requests (no network).
final class FakeKeyTransport: KeyCheckTransport, @unchecked Sendable {
    var status = 200
    var body = Data("{}".utf8)
    var fails = false
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { _requests } }

    init(_ status: Int = 200, _ body: String = "{}", fails: Bool = false) {
        self.status = status; self.body = Data(body.utf8); self.fails = fails
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        if fails { throw URLError(.notConnectedToInternet) }
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite struct KeyCheckTests {
    @Test(.timeLimit(.minutes(1))) func geminiReadsTheModelWithTheKeyHeader() async {
        let t = FakeKeyTransport(200, #"{"name":"models/gemini-nano-banana-2.1"}"#)
        let r = await ArtAPIKeys.test(.gemini, model: "gemini-nano-banana-2.1", key: " AIzaTESTKEY1234 ", transport: t)
        #expect(r.isOK)
        #expect(r.message.contains("gemini-nano-banana-2.1 is available"))
        let req = t.requests[0]
        #expect(req.httpMethod == "GET")
        #expect(req.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-2.1")
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaTESTKEY1234")
        #expect(req.url?.query == nil)   // the key never goes in the URL
    }

    @Test(.timeLimit(.minutes(1))) func openAIReadsTheModelWithBearer() async {
        let t = FakeKeyTransport(200, #"{"id":"gpt-image-2.6-flare","object":"model"}"#)
        let r = await ArtAPIKeys.test(.openai, model: "gpt-image-2.6-flare", key: "sk-proj-abc123WXYZ", transport: t)
        #expect(r.isOK)
        #expect(t.requests[0].url?.absoluteString == "https://api.openai.com/v1/models/gpt-image-2.6-flare")
        #expect(t.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer sk-proj-abc123WXYZ")
    }

    @Test(.timeLimit(.minutes(1))) func geminiErrorsMapToAdvice() async {
        let cases: [(Int, String, KeyProblem)] = [
            (400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#, .invalidKey),
            (404, #"{"error":{"code":404,"message":"models/nope is not found for API version v1beta","status":"NOT_FOUND"}}"#, .modelUnavailable),
            (429, #"{"error":{"code":429,"message":"Quota exceeded for metric: generate_content_free_tier_requests, limit: 0","status":"RESOURCE_EXHAUSTED"}}"#, .billing),
            (429, #"{"error":{"code":429,"message":"Resource has been exhausted (e.g. check quota).","status":"RESOURCE_EXHAUSTED"}}"#, .rateLimited),
            (403, #"{"error":{"code":403,"message":"Billing account not set up; prepay to use this model.","status":"PERMISSION_DENIED"}}"#, .billing),
            (403, #"{"error":{"code":403,"message":"Requests from this client are blocked.","status":"PERMISSION_DENIED"}}"#, .invalidKey),
            (500, "oops", .unexpected),
        ]
        for (status, body, want) in cases {
            let r = await ArtAPIKeys.test(.gemini, model: "m", key: "AIzaX", transport: FakeKeyTransport(status, body))
            #expect(r.outcome == .problem(want), "\(status) \(body)")
            #expect(!r.message.isEmpty)
            #expect(!(r.detail ?? "").contains("AIzaX"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func openAIErrorsMapToAdvice() async {
        let cases: [(Int, String, KeyProblem)] = [
            (401, #"{"error":{"message":"Incorrect API key provided: sk-abc***wxyz.","code":"invalid_api_key"}}"#, .invalidKey),
            (404, #"{"error":{"message":"The model `gpt-image-2.6-flare` does not exist or you do not have access to it.","code":"model_not_found"}}"#, .modelUnavailable),
            (403, #"{"error":{"message":"Your organization must be verified to use the model `gpt-image-2.6-flare`.","code":null}}"#, .verification),
            (403, #"{"error":{"code":"unsupported_country_region_territory","message":"Country, region, or territory not supported"}}"#, .unexpected),
            (429, #"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","code":"insufficient_quota"}}"#, .billing),
            (429, #"{"error":{"message":"Rate limit reached for requests","code":"rate_limit_exceeded"}}"#, .rateLimited),
        ]
        for (status, body, want) in cases {
            let r = await ArtAPIKeys.test(.openai, model: "gpt-image-2.6-flare", key: "sk-x", transport: FakeKeyTransport(status, body))
            #expect(r.outcome == .problem(want), "\(status) \(body)")
        }
        #expect(KeyCheckResult.advice(.verification, provider: .openai, model: "m").contains("Verify Organization"))
    }

    @Test(.timeLimit(.minutes(1))) func networkAndMissingKey() async {
        let r = await ArtAPIKeys.test(.openai, key: "sk-x", transport: FakeKeyTransport(fails: true))
        #expect(r.outcome == .problem(.network))
        let none = await ArtAPIKeys.test(.gemini, key: "  ", transport: FakeKeyTransport())
        #expect(none.outcome == .problem(.missingKey))
    }

    @Test func providerDetectionCleaningAndMasking() {
        #expect(ArtProvider.detect(key: "sk-proj-AbC_123") == .openai)
        #expect(ArtProvider.detect(key: "  AIzaSyD-abc \n") == .gemini)
        #expect(ArtProvider.detect(key: "\"sk-abc\"") == .openai)
        #expect(ArtProvider.detect(key: "OPENAI_API_KEY=sk-abc") == .openai)
        #expect(ArtProvider.detect(key: "GEMINI_API_KEY=AIzaXYZ") == .gemini)
        #expect(ArtProvider.detect(key: "Bearer sk-abc") == .openai)
        #expect(ArtProvider.detect(key: "hello world") == nil)
        #expect(ArtProvider.detect(key: "") == nil)
        #expect(ArtAPIKeys.masked("sk-proj-abcdefWXYZ") == "…WXYZ")
        #expect(ArtAPIKeys.masked("abc") == "…")
        #expect(ArtProvider.gemini.keyPageURL.absoluteString == "https://aistudio.google.com/apikey")
        #expect(ArtProvider.openai.keyPageURL.absoluteString == "https://platform.openai.com/api-keys")
        #expect(ArtProvider.openai.verificationURL != nil && ArtProvider.gemini.verificationURL == nil)
    }

    @Test func generationErrorsGetTheSameAdvice() {
        let e = ArtGenerationError.http(.openai, 429, "You exceeded your current quota, please check your plan and billing details.")
        #expect(e.advice?.contains("API credit") == true)
        #expect(ArtGenerationError.http(.gemini, 500, "internal").advice == nil)
        #expect(ArtGenerationError.missingKey(.gemini).advice == nil)
    }
}
