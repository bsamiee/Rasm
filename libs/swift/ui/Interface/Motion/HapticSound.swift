public import AppKit
private import AVFAudio
internal import Caching
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum SoundSource: Hashable, Sendable {
    case file(URL)
    case pcm(SoundSamples)
}

public struct SoundSamples: Hashable, Sendable {
    public let samples: [Float]
    public let sampleRate: Double

    public init?(samples: [Float], sampleRate: Double) {
        switch sampleRate {
        case 0... where sampleRate > 0 && sampleRate.isFinite && !samples.isEmpty && samples.allSatisfy(\.isFinite):
            self.samples = samples
            self.sampleRate = sampleRate
        default: return nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class HapticGate<ClockType: Clock<Duration>> {
    public nonisolated static var defaultMinimumInterval: Duration { .milliseconds(20) }

    public nonisolated static var defaultPerformer: @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void {
        { pattern, timing in NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: timing) }
    }

    private let clock: ClockType
    private let minimumInterval: Duration
    private let performer: @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void
    private var lastPerformedAt: ClockType.Instant?

    public init(
        clock: ClockType, minimumInterval: Duration = HapticGate.defaultMinimumInterval,
        performer: @escaping @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void = HapticGate.defaultPerformer
    ) {
        self.minimumInterval = max(.zero, minimumInterval)
        self.clock = clock
        self.performer = performer
    }

    @discardableResult public func trigger(
        _ pattern: NSHapticFeedbackManager.FeedbackPattern = .alignment, timing: NSHapticFeedbackManager.PerformanceTime = .default, policy: MotionPolicy = .system
    ) -> Bool {
        let now = clock.now
        switch (policy, lastPerformedAt.map { last in last.duration(to: now) }) {
        case (.disabled, _): return false
        case (_, let elapsed?) where elapsed < minimumInterval: return false
        default:
            lastPerformedAt = now
            performer(pattern, timing)
            return true
        }
    }

    public func reset() { lastPerformedAt = nil }
}

extension HapticGate where ClockType == ContinuousClock {
    public static let shared = HapticGate()

    public convenience init(
        minimumInterval: Duration = HapticGate.defaultMinimumInterval,
        performer: @escaping @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void = HapticGate.defaultPerformer
    ) { self.init(clock: ContinuousClock(), minimumInterval: minimumInterval, performer: performer) }
}

public actor SoundEffectPlayer {
    public static let shared = SoundEffectPlayer()

    private struct Voice {
        struct Playback {
            let id: UInt64
            let completion: AsyncStream<Void>.Continuation
        }

        let node: AVAudioPlayerNode
        var format: AVAudioFormat?
        var playback: Playback?

        mutating func stop() {
            let active = playback.take()
            node.stop()
            active?.completion.finish()
        }
    }

    private let engine: AVAudioEngine
    private let poolCapacity: Int
    private let maximumDuration: Duration
    private var voices: [Voice] = []
    private var playbackSequence: UInt64 = 0
    private var buffers: BoundedCache<SoundSource, AVReadOnlyAudioPCMBuffer>?

    public init(poolSize: Int = 8, maximumDuration: Duration = .seconds(10), maximumCacheCount: Int = 32) {
        let engine = AVAudioEngine()
        engine.isAutoShutdownEnabled = true
        self.engine = engine
        poolCapacity = max(1, poolSize)
        self.maximumDuration = max(.zero, maximumDuration)
        buffers = maximumCacheCount > 0 ? BoundedCache(capacity: maximumCacheCount) : nil
    }

    public func preload(_ source: SoundSource) throws { _ = try loadBuffer(for: source) }

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0) async throws {
        try Task.checkCancellation()
        let buffer = try loadBuffer(for: source)
        let index = try acquireVoice(for: buffer.format)
        let node = voices[index].node
        try (engine.isRunning ? nil : engine)?.start()
        try Task.checkCancellation()
        playbackSequence &+= 1
        let id = playbackSequence
        let (completion, continuation) = AsyncStream.makeStream(of: Void.self)
        voices[index].playback = Voice.Playback(id: id, completion: continuation)
        defer {
            switch voices[index].playback {
            case let active? where active.id == id: voices[index].stop()
            default: break
            }
        }

        node.volume = volume.isFinite ? min(max(volume, 0), 1) : 1
        node.pan = pan.isFinite ? min(max(pan, -1), 1) : 0
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { continuation.finish() }
        try node.playAudio()
        var iterator = completion.makeAsyncIterator()
        _ = await iterator.next(isolation: self)
        try Task.checkCancellation()
    }

    public func stopAll() {
        voices.indices.forEach { voices[$0].stop() }
        engine.stop()
    }

    public func clearCache() { buffers?.removeAll() }

    private func loadBuffer(for source: SoundSource) throws -> AVReadOnlyAudioPCMBuffer {
        switch buffers?.touch(source) {
        case let buffer?: return buffer
        case nil:
            let buffer = try readBuffer(for: source)
            buffers?[source] = buffer
            return buffer
        }
    }

    private func readBuffer(for source: SoundSource) throws -> AVReadOnlyAudioPCMBuffer {
        let seconds = maximumDuration / .seconds(1)
        switch source {
        case .file(let url):
            let file = try AVAudioFile(forReading: url)
            let length = file.length
            switch AVAudioFrameCount(exactly: length) {
            case let frameCount? where Double(length) <= (seconds * file.processingFormat.sampleRate).rounded(.up): return try file.read(frameCount: frameCount)
            default: throw CocoaError(.fileReadTooLarge)
            }
        case .pcm(let clip):
            switch AVAudioFrameCount(exactly: clip.samples.count) {
            case let frameCount? where Double(clip.samples.count) <= (seconds * clip.sampleRate).rounded(.up):
                let audio = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1).flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) }
                switch audio {
                case let audio?:
                    audio.frameLength = frameCount
                    switch unsafe audio.mutableChannelData(0) {
                    case .float(var channel): _ = channel.withUnsafeMutableBufferPointer { storage in unsafe storage.update(fromContentsOf: clip.samples) }
                    default: throw CocoaError(.fileReadUnknown)
                    }
                    return unsafe AVReadOnlyAudioPCMBuffer(unsafeRetaining: audio)
                case nil: throw CocoaError(.fileReadUnknown)
                }
            default: throw CocoaError(.fileReadTooLarge)
            }
        }
    }

    private func acquireVoice(for format: AVAudioFormat) throws -> Int {
        let index: Int
        switch (voices.firstIndex { voice in voice.playback == nil }, voices.count < poolCapacity) {
        case (let available?, _): index = available
        case (nil, true):
            let node = AVAudioPlayerNode()
            engine.attach(node)
            index = voices.count
            voices.append(Voice(node: node))
        case (nil, false):
            index = voices.indices.min { lhs, rhs in (voices[lhs].playback?.id ?? 0) < (voices[rhs].playback?.id ?? 0) } ?? 0
            voices[index].stop()
        }
        let voice = voices[index]
        switch voice.format {
        case format: break
        default:
            voices[index].format = nil
            try engine.connectNode(voice.node, to: engine.mainMixerNode, format: format)
            voices[index].format = format
        }
        return index
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionSensoryFeedback<Trigger: Equatable>(_ feedback: SensoryFeedback, trigger: Trigger) -> some View { modifier(MotionSensoryFeedbackModifier(feedback: feedback, trigger: trigger)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionSensoryFeedbackModifier<Trigger: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let feedback: SensoryFeedback
    let trigger: Trigger

    func body(content: Content) -> some View { content.sensoryFeedback(feedback, trigger: trigger) { _, _ in policy != .disabled } }
}
