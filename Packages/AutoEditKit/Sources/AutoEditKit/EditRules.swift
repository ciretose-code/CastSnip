import Foundation

/// Python's round() (half to even), so frame arithmetic matches the reference.
@inline(__always) func pyRound(_ x: Double) -> Int { Int(x.rounded(.toNearestOrEven)) }

public struct FillerProposal: Codable, Sendable, Identifiable, Equatable {
    public enum Tier: String, Codable, Sendable { case auto, review }
    public var id: String { "\(track)-\(startFrame)" }
    public var track: Int
    public var score: Float
    public var detectedStartSec: Double, detectedEndSec: Double
    public var coreStartSec: Double, coreEndSec: Double
    public var startSec: Double, endSec: Double
    public var startFrame: Int64, endFrame: Int64, fadeFrames: Int64
    public var sampleRate: Double
    public var context: String      // isolated | in_speech
    public var role: String         // speaker | listener
    public var otherSpeechFraction: Double
    public var flags: [String]
    public var tier: Tier
    /// Whether this filler will be removed. Defaults to tier == .auto; the user toggles it.
    public var isEnabled: Bool

    public init(track: Int, score: Float, detectedStartSec: Double, detectedEndSec: Double, coreStartSec: Double,
                coreEndSec: Double, startSec: Double, endSec: Double, startFrame: Int64, endFrame: Int64,
                fadeFrames: Int64, sampleRate: Double, context: String, role: String, otherSpeechFraction: Double,
                flags: [String], tier: Tier, isEnabled: Bool) {
        self.track = track; self.score = score; self.detectedStartSec = detectedStartSec
        self.detectedEndSec = detectedEndSec; self.coreStartSec = coreStartSec; self.coreEndSec = coreEndSec
        self.startSec = startSec; self.endSec = endSec; self.startFrame = startFrame; self.endFrame = endFrame
        self.fadeFrames = fadeFrames; self.sampleRate = sampleRate; self.context = context; self.role = role
        self.otherSpeechFraction = otherSpeechFraction; self.flags = flags; self.tier = tier; self.isEnabled = isEnabled
    }
}

/// Ports of `filler_model/gate.py` and `filler_model/edits.plan`.
public struct EditRules: Sendable {
    public var edges: ModelManifest.Edges
    public var tAuto: Float
    public var speechClass: Int
    static let fps = 100.0

    /// 10 ms peak |x| frames of `samples[first ..< first + length]` (drops a partial frame).
    static func peaks(_ x: [Float], first: Int, length: Int, rate: Double) -> [Float] {
        let hop = Int(rate) / 100
        let end = min(x.count, first + length)
        let n = max(0, (end - first) / hop)
        var out = [Float](repeating: 0, count: n)
        for f in 0..<n {
            var m: Float = 0
            let s = first + f * hop
            for i in s..<(s + hop) { m = max(m, abs(x[i])) }
            out[f] = m
        }
        return out
    }

    func widen(_ start: Double, _ end: Double, _ loud: [Bool], fade: Double, guard guardSec: Double, bridge: Bool) -> (Double, Double) {
        let n = loud.count
        var a = pyRound(start * Self.fps), b = pyRound(end * Self.fps)
        while a > 0 && loud[a - 1] { a -= 1 }
        while b < n && loud[b] { b += 1 }
        while bridge {
            guard let k = (2...edges.bridge).first(where: { a - $0 >= 0 && loud[a - $0] }) else { break }
            var run = 0
            while a - k - run >= 0 && loud[a - k - run] { run += 1 }
            if run > edges.flicker { break }
            a -= k + run - 1
        }
        while bridge {
            guard let k = (1..<edges.bridge).first(where: { b + $0 < n && loud[b + $0] }) else { break }
            var run = 0
            while b + k + run < n && loud[b + k + run] { run += 1 }
            if run > edges.flicker { break }
            b += k + run
        }
        let reach = pyRound(fade * Self.fps)
        var left = a
        while left > 0 && a - left < reach && !loud[left - 1] { left -= 1 }
        var right = b
        while right < n && right - b < reach && !loud[right] { right += 1 }
        let g = pyRound(guardSec * Self.fps)
        if left > 0 && a - left < reach { left = min(a, left + g) }
        if right < n && right - b < reach { right = max(b, right - g) }
        return (Double(left) / Self.fps, Double(right) / Self.fps)
    }

    func speechFraction(_ cls: [UInt8], _ a: Double, _ b: Double) -> Double {
        let lo = max(0, Int(a * Self.fps)), hi = min(cls.count, Int((b * Self.fps).rounded(.up)))
        guard hi > lo else { return 0 }
        var k = 0
        for i in lo..<hi where Int(cls[i]) == speechClass { k += 1 }
        return Double(k) / Double(hi - lo)
    }

    /// One proposal from one event. `samples` is the track's full decode at `rate`;
    /// `own`/`other` are 100 fps argmax classes.
    public func plan(_ e: FillerEvent, samples: [Float], rate: Double, own: [UInt8], other: [UInt8]) -> FillerProposal {
        let first = max(0, pyRound((e.startSec - 1) * rate))
        let length = pyRound((e.endSec + 1) * rate) - first
        let offset = Double(first) / rate
        let loud = Self.peaks(samples, first: first, length: length, rate: rate).map { $0 >= edges.threshold }
        let rs = e.startSec - offset, re = e.endSec - offset
        var core = widen(rs, re, loud, fade: 0, guard: 0, bridge: false)
        var (start, end) = widen(rs, re, loud, fade: edges.fade, guard: edges.`guard`, bridge: true)
        var left = pyRound(core.0 * Self.fps), right = pyRound(core.1 * Self.fps)
        let lo = pyRound(start * Self.fps), hi = pyRound(end * Self.fps)
        let base = pyRound(offset * Self.fps)
        while left > lo && Int(own[base + left - 1]) != speechClass { left -= 1 }
        while right < hi && base + right < own.count && Int(own[base + right]) != speechClass { right += 1 }
        start = Double(left) / Self.fps + offset
        end = Double(right) / Self.fps + offset
        core = (core.0 + offset, core.1 + offset)
        let q = pyRound(edges.isolationGap * Self.fps)
        let ca = pyRound((core.0 - offset) * Self.fps), cb = pyRound((core.1 - offset) * Self.fps)
        let isolated = ca >= q && cb + q <= loud.count && !loud[(ca - q)..<ca].contains(true) && !loud[cb..<(cb + q)].contains(true)
        var flags: [String] = []
        let otherSpeech = speechFraction(other, start, end)
        if otherSpeech > edges.otherSpeechFraction { flags.append("other_host_speech") }
        if speechFraction(own, core.0, core.1) > 0.5 { flags.append("target_speech") }
        let ownFloor = speechFraction(own, start - edges.roleWindow, end + edges.roleWindow)
        let otherFloor = speechFraction(other, start - edges.roleWindow, end + edges.roleWindow)
        let role = ownFloor >= otherFloor ? "speaker" : "listener"
        if role == "listener" { flags.append("listener_role") }
        let fade = max(pyRound(edges.minimumFade * rate), pyRound(min(core.0 - start, end - core.1) * rate))
        let tier: FillerProposal.Tier = e.score >= tAuto && isolated && flags.isEmpty ? .auto : .review
        return FillerProposal(track: e.track, score: e.score, detectedStartSec: e.startSec, detectedEndSec: e.endSec,
                              coreStartSec: core.0, coreEndSec: core.1, startSec: start, endSec: end,
                              startFrame: Int64(pyRound(start * rate)), endFrame: Int64(pyRound(end * rate)),
                              fadeFrames: Int64(fade), sampleRate: rate, context: isolated ? "isolated" : "in_speech",
                              role: role, otherSpeechFraction: otherSpeech, flags: flags, tier: tier, isEnabled: tier == .auto)
    }
}
