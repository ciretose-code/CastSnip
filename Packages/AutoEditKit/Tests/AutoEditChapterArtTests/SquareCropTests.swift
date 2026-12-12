import CoreGraphics
import Foundation
import Testing
@testable import AutoEditChapterArt

extension ImageAnalysisTests {
struct SquareCropTests {
    typealias A = SquareCropper.Analysis

    func heat(_ w: Int, _ h: Int, hot: (Int, Int) -> Bool) -> A {
        var a = A()
        a.gridW = w; a.gridH = h
        a.heat = (0..<h).flatMap { y in (0..<w).map { x in hot(x, y) ? 1 : 0.01 } }
        return a
    }

    @Test(.timeLimit(.minutes(1))) func cropFollowsSaliency() {
        let c = SquareCropper()
        let right = c.plan(width: 2000, height: 1000, analysis: heat(68, 68) { x, _ in x > 55 })
        #expect(right.mode == .crop && right.side == 1000 && right.x == 1000 && right.y == 0)
        let left = c.plan(width: 2000, height: 1000, analysis: heat(68, 68) { x, _ in x < 10 })
        #expect(left.x == 0)
        let top = c.plan(width: 800, height: 1600, analysis: heat(68, 68) { _, y in y < 12 })
        #expect(top.y == 0 && top.x == 0 && top.side == 800)
        let flat = c.plan(width: 2000, height: 1000, analysis: A())
        #expect(flat.x == 500)   // nothing salient: centred
    }

    @Test(.timeLimit(.minutes(1))) func squareSourceIsUntouched() {
        let p = SquareCropper().plan(width: 1201, height: 1200, analysis: A())
        #expect(p.mode == .crop && p.side == 1200 && p.x == 0)
    }

    @Test(.timeLimit(.minutes(1))) func avoidsSlicingTextAndFaces() {
        var a = heat(68, 68) { x, _ in x > 20 && x < 34 }   // salient just left of centre
        a.text = [CGRect(x: 0.05, y: 0.1, width: 0.4, height: 0.05)]   // headline across the left
        let p = SquareCropper().plan(width: 2000, height: 1000, analysis: a)
        // The window either contains the whole headline (starts at or before x=100) or none of it (starts after 900).
        #expect(p.x <= 120 || p.x >= 880, "\(p)")   // text boxes are padded: a 2% edge is tolerated
        var f = A()
        f.faces = [CGRect(x: 0.6, y: 0.2, width: 0.15, height: 0.3)]
        let pf = SquareCropper().plan(width: 2000, height: 1000, analysis: f)
        #expect(Double(pf.x) <= 0.6 * 2000 && Double(pf.x + pf.side) >= 0.75 * 2000)
    }

    @Test(.timeLimit(.minutes(1))) func wideTextFitsInsteadOfCutting() {
        var a = A()
        a.text = [CGRect(x: 0.05, y: 0.4, width: 0.9, height: 0.1), CGRect(x: 0.1, y: 0.55, width: 0.8, height: 0.08)]
        let p = SquareCropper().plan(width: 1600, height: 1000, analysis: a)
        #expect(p.mode == .fit)
        #expect(p.side == 1600)
    }

    @Test(.timeLimit(.minutes(2))) func renderedSquaresAreExactAndSmall() throws {
        let c = SquareCropper()
        let big = TestImages.make(width: 2400, height: 1500, subject: CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.5))
        let (jpeg, plan) = try c.square(big)
        let out = try #require(ArtImage.decode(jpeg))
        #expect(out.width == 1400 && out.height == 1400)
        #expect(jpeg.count < 500_000)
        #expect(plan.mode == .crop)
        #expect(plan.x > 450)   // moved toward the subject on the right

        let small = TestImages.make(width: 500, height: 400, subject: CGRect(x: 0.4, y: 0.3, width: 0.2, height: 0.3))
        let (sj, _) = try c.square(small)
        let so = try #require(ArtImage.decode(sj))
        #expect(so.width == 600 && so.height == 600)   // small sources are brought up to the minimum

        let (fj, fp) = try c.square(big, mode: .fit)
        #expect(fp.mode == .fit)
        let fo = try #require(ArtImage.decode(fj))
        #expect(fo.width == 1400 && fo.height == 1400)

        #expect(throws: ImageDecodeError.tooSmall(width: 250, height: 200)) {
            try c.square(TestImages.make(width: 250, height: 200))
        }
        #expect(throws: ImageDecodeError.undecodable) { try c.square(Data("not an image".utf8)) }
    }

    /// More crops at once than the machine has cores: each must suspend its task rather than hold a pool thread.
    @Test(.timeLimit(.minutes(1))) func manyConcurrentCropsAllFinish() async throws {
        let n = 2 * ProcessInfo.processInfo.activeProcessorCount + 2
        let images = (0..<n).map { i in
            TestImages.make(width: 640, height: 400, subject: CGRect(x: 0.55, y: 0.2, width: 0.3, height: 0.5), seed: UInt64(i + 1))
        }
        let c = SquareCropper()
        let sides = try await withThrowingTaskGroup(of: Int.self) { group in
            for image in images {
                group.addTask {
                    let (jpeg, _) = try await c.square(image, mode: .crop)
                    let out = try #require(ArtImage.decode(jpeg))
                    #expect(out.width == out.height)
                    return out.width
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(sides.count == n)
        #expect(sides.allSatisfy { $0 == 600 })   // 400 px short side is brought up to the 600 px minimum
    }

    @Test(.timeLimit(.minutes(1))) func containmentFindsAHandCrop() throws {
        let img = TestImages.make(width: 1600, height: 1000, subject: CGRect(x: 0.5, y: 0.3, width: 0.2, height: 0.3), seed: 7)
        let crop = try #require(img.cropping(to: CGRect(x: 700, y: 200, width: 600, height: 520)))
        let hit = ImageSimilarity.containment(crop, in: img)
        #expect(hit.score > 0.9)
        #expect(abs(hit.rect.minX - 700.0 / 1600) < 0.05)
        let other = TestImages.make(width: 1600, height: 1000, subject: CGRect(x: 0.1, y: 0.6, width: 0.2, height: 0.2), seed: 99)
        #expect(ImageSimilarity.containment(crop, in: other).score < 0.85)
        #expect(ImageSimilarity.hamming(ImageSimilarity.dHash(img), ImageSimilarity.dHash(img)) == 0)
    }
}

struct HandCropTests {
    @Test(.timeLimit(.minutes(1))) func squareRegionIsCroppedExactly() throws {
        let image = TestImages.make(width: 2000, height: 1000)
        let (jpeg, plan) = try SquareCropper().square(image, region: CGRect(x: 300, y: 100, width: 800, height: 800))
        #expect(plan.mode == .crop && plan.x == 300 && plan.y == 100 && plan.side == 800)
        let out = try #require(ArtImage.decode(jpeg))
        #expect(out.width == out.height && out.width == 800)
    }

    @Test(.timeLimit(.minutes(1))) func otherShapesAreFittedAndRegionsClamped() throws {
        let image = TestImages.make(width: 2000, height: 1000)
        let (jpeg, plan) = try SquareCropper().square(image, region: CGRect(x: 1500, y: 0, width: 900, height: 600))
        #expect(plan.mode == .fit && plan.sourceWidth == 500 && plan.sourceHeight == 600)   // clamped to the image
        let out = try #require(ArtImage.decode(jpeg))
        #expect(out.width == out.height)
        #expect(throws: ImageDecodeError.self) { try SquareCropper().square(image, region: CGRect(x: 0, y: 0, width: 50, height: 50)) }
    }

    @Test(.timeLimit(.minutes(1))) func pageOriginAndLabelCropRoundTrip() throws {
        let data = try JSONEncoder().encode(ArtCandidate.Origin.page)
        #expect(try JSONDecoder().decode(ArtCandidate.Origin.self, from: data) == .page)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try ChapterArtLabel(app: "CastSnip", window: "metadata", action: .pick, chapterTitle: "Bees", chapterURL: nil,
                            topicHeading: nil, episode: nil, offered: [], picked: nil,
                            crop: CGRect(x: 10, y: 20, width: 300, height: 300)).append(in: dir)
        let file = try #require(try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        #expect(try ChapterArtLabel.read(file).first?.crop == [10, 20, 300, 300])
    }
}
}   // ImageAnalysisTests
