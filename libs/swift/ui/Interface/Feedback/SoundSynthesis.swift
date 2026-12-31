private import AVFAudio
internal import Algorithms
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SoundSynthesis: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Partial: Hashable, Sendable {
        public var ratio: Double
        public var gain: Double
    }

    public static let rise = Self(start: 150, end: 600, duration: .milliseconds(80))
    public static let wobble = Self(start: 180, end: 130, duration: .milliseconds(120), attack: .milliseconds(10), vibratoRate: 20, vibratoDepth: 20)

    public static let click = Self(
        start: 2_200, end: 2_200, duration: .milliseconds(15), attack: .milliseconds(1), decay: 4,
        partials: [Partial(ratio: 1, gain: 1), Partial(ratio: 2.3, gain: 0.5), Partial(ratio: 3.7, gain: 0.3)])

    public var start: Double
    public var end: Double
    public var duration: Duration
    public var glide: UnitCurve = .easeOut
    public var attack: Duration = .milliseconds(5)
    public var decay: Double = 2
    public var gain: Double = 0.4
    public var vibratoRate: Double = 0
    public var vibratoDepth: Double = 0
    public var partials: [Partial] = [Partial(ratio: 1, gain: 1)]

    public func samples(at rate: Double = 48_000) -> SoundSamples? {
        let length = (duration / .seconds(1) * rate).rounded(.up)
        let frames: Range<AVAudioFrameCount>
        switch AVAudioFrameCount(exactly: length) {
        case let count?
        where count > 0 && rate.positiveFinite != nil && [start, end, decay, gain, vibratoRate, vibratoDepth, end - start].allSatisfy(\.isFinite)
            && partials.allSatisfy({ $0.ratio.isFinite && $0.gain.isFinite }):
            frames = 0..<count
        case .some, nil: return nil
        }
        let attacked = max(1, attack / .seconds(1) * rate)
        let pitches = frames.lazy.map { frame in frequency(at: Double(frame) / length, after: Double(frame) / rate) }
        let highest =
            switch glide {
            case .linear, .easeIn, .easeOut, .easeInOut: max(abs(start), abs(end)) + abs(vibratoDepth)
            default: pitches.map { pitch in abs(pitch) }.max() ?? 0
            }
        let audible = partials.filter { partial in abs(partial.ratio) * highest < rate / 2 }
        let loudness = partials.reduce(Double.leastNormalMagnitude) { total, partial in total + abs(partial.gain) }
        let turns = pitches.reductions(0.0) { turned, pitch in turned + pitch / rate }
        let signal = zip(frames, turns).map { frame, turned in
            let envelope: Double = min(Double(frame) / attacked, 1) * pow(1 - Double(frame) / length, decay)
            let wave = audible.reduce(0.0) { total, partial in total + partial.gain * sin(2 * Double.pi * partial.ratio * turned) }
            return Float(gain * envelope * wave / loudness)
        }
        return SoundSamples(samples: signal, sampleRate: rate)
    }

    private func frequency(at progress: Double, after elapsed: TimeInterval) -> Double {
        let vibrato: Double = vibratoDepth * (1 - progress) * sin(2 * Double.pi * vibratoRate * elapsed)
        return start + (end - start) * glide.value(at: progress) + vibrato
    }
}
