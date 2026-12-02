//
//  ChapterArtKeyHelpTests.swift
//  CastSnipTests
//
//  Settings → Chapter Art key help: Paste recognizes the provider, saves (to a fake Keychain)
//  and tests the key; Test Key reports the provider's answer as advice. No network or Keychain.
//

import AutoEditChapterArt
import Foundation
import Security
import Testing
@testable import CastSnip

private final class CannedKeyTransport: KeyCheckTransport, @unchecked Sendable {
    let status: Int
    let body: String
    private let lock = NSLock()
    private var _auth: [String] = []
    var auth: [String] { lock.withLock { _auth } }

    init(_ status: Int, _ body: String = "{}") { self.status = status; self.body = body }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            _auth.append(request.value(forHTTPHeaderField: "x-goog-api-key") ?? request.value(forHTTPHeaderField: "Authorization") ?? "")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
struct ChapterArtKeyHelpTests {
    private func model(_ transport: CannedKeyTransport) -> (ChapterArtModel, () -> [ArtProvider: String?]) {
        let defaults = UserDefaults(suiteName: "chapter-art-keys-\(UUID().uuidString)")!
        let m = ChapterArtModel(directory: FileManager.default.temporaryDirectory, defaults: defaults)
        var written: [ArtProvider: String?] = [:]
        m.keychainWrite = { key, p in written[p] = key; return errSecSuccess }
        m.storedKey = { p in written[p] ?? nil }
        m.keyTransport = transport
        return (m, { written })
    }

    @Test(.timeLimit(.minutes(1))) func pasteRecognizesSavesAndTestsAnOpenAIKey() async {
        let t = CannedKeyTransport(200, #"{"id":"gpt-image-2.6-flare"}"#)
        let (m, written) = model(t)
        let outcome = await m.pasteKey("  OPENAI_API_KEY=sk-proj-secret1234WXYZ\n")
        #expect(outcome == .saved(.openai, masked: "…WXYZ"))
        #expect(written()[.openai] == "sk-proj-secret1234WXYZ")
        #expect(m.hasKey(.openai))
        #expect(m.keyChecks[.openai]?.isOK == true)
        #expect(t.auth == ["Bearer sk-proj-secret1234WXYZ"])
        #expect(m.checkingKeys.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func pasteRecognizesAGeminiKeyAndReportsBilling() async {
        let t = CannedKeyTransport(429, #"{"error":{"code":429,"message":"Quota exceeded for metric: free_tier_requests, limit: 0","status":"RESOURCE_EXHAUSTED"}}"#)
        let (m, written) = model(t)
        let outcome = await m.pasteKey("AIzaSyTESTkey9876")
        #expect(outcome == .saved(.gemini, masked: "…9876"))
        #expect(written()[.gemini] == "AIzaSyTESTkey9876")
        #expect(m.keyChecks[.gemini]?.outcome == .problem(.billing))
        #expect(m.keyChecks[.gemini]?.message.contains("prepay") == true)
        #expect(!(m.keyChecks[.gemini]?.message.contains("AIzaSyTESTkey9876") ?? true))
    }

    @Test(.timeLimit(.minutes(1))) func pasteRejectsTextThatIsNotAKey() async {
        let (m, written) = model(CannedKeyTransport(200))
        #expect(await m.pasteKey("hello there") == .unrecognized)
        #expect(await m.pasteKey(nil) == .empty)
        #expect(written().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func testKeyUsesTheSavedKeyAndClearsOnChange() async {
        let t = CannedKeyTransport(401, #"{"error":{"message":"Incorrect API key provided","code":"invalid_api_key"}}"#)
        let (m, _) = model(t)
        m.saveKey("sk-old0000", for: .openai)
        await m.testKey(.openai)
        #expect(t.auth == ["Bearer sk-old0000"])
        #expect(m.keyChecks[.openai]?.outcome == .problem(.invalidKey))
        m.saveKey("sk-new1111", for: .openai)
        #expect(m.keyChecks[.openai] == nil)   // a stale result isn't shown for a new key
    }

    @Test(.timeLimit(.minutes(1))) func testKeyWithoutAKeySaysSo() async {
        let (m, _) = model(CannedKeyTransport(200))
        await m.testKey(.gemini)
        #expect(m.keyChecks[.gemini]?.outcome == .problem(.missingKey))
    }
}
