import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AutoEditChapterArt

/// Parent of every suite whose tests crop an image, so that those tests run one at a time.
///
/// `SquareCropper` blocks its thread inside Vision, and Vision needs a free thread from the same pool to
/// finish. When as many tests are waiting on it as the Mac has cores, none can finish and the run hangs;
/// a test's own time limit cannot fire either. Add a suite that crops an image inside an
/// `extension ImageAnalysisTests`.
@Suite(.serialized) struct ImageAnalysisTests {}

/// Synthetic images: a dark textured background with a bright subject block.
enum TestImages {
    static func make(width: Int, height: Int, subject: CGRect? = nil, seed: UInt64 = 1, hue: Double = 0.2) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var rng = seed
        func rand() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 33) / Double(1 << 31) }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.12, blue: 0.15, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<60 {   // texture so hashes and correlation have something to hold on to
            ctx.setFillColor(CGColor(red: rand() * 0.4, green: rand() * 0.4, blue: rand() * 0.4, alpha: 1))
            ctx.fill(CGRect(x: rand() * Double(width), y: rand() * Double(height), width: rand() * Double(width) / 4, height: rand() * Double(height) / 4))
        }
        if let s = subject {   // top-left normalized
            let r = CGRect(x: s.minX * Double(width), y: (1 - s.maxY) * Double(height), width: s.width * Double(width), height: s.height * Double(height))
            ctx.setFillColor(CGColor(red: 1, green: 0.85, blue: hue, alpha: 1))
            ctx.fillEllipse(in: r)
        }
        return ctx.makeImage()!
    }

    static func png(_ image: CGImage) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}

/// In-memory web: URL string -> (body, content type) or a status code; records requests.
final class FakeWeb: HTTPFetching, @unchecked Sendable {
    var pages: [String: (Data, String)] = [:]
    var statuses: [String: Int] = [:]
    var postResponse: (Int, Data) = (200, Data())
    private let lock = NSLock()
    private var _gets: [String] = []
    private var _posts: [(url: URL, headers: [String: String], body: Data)] = []
    var gets: [String] { lock.withLock { _gets } }
    var posts: [(url: URL, headers: [String: String], body: Data)] { lock.withLock { _posts } }

    func html(_ url: String, _ body: String) { pages[url] = (Data(body.utf8), "text/html; charset=utf-8") }
    func image(_ url: String, _ image: CGImage) { pages[url] = (TestImages.png(image), "image/png") }

    func get(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _gets.append(url.absoluteString) }
        if let code = statuses[url.absoluteString] { throw FetchError.status(code, url) }
        guard let (data, type) = pages[url.absoluteString] else { throw FetchError.status(404, url) }
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!)
    }

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _posts.append((url, headers, body)) }
        return (postResponse.1, HTTPURLResponse(url: url, statusCode: postResponse.0, httpVersion: nil, headerFields: nil)!)
    }
}
