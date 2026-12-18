private import AVFAudio
public import AppKit
internal import Containers
internal import Encoding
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

    isolated deinit { stopAll() }

    public func preload(_ source: SoundSource) throws(InterfaceError) { _ = try loadBuffer(for: source) }

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0, policy: MotionPolicy = .system) async throws(InterfaceError) {
        switch policy {
        case .disabled: ()
        case .system, .reduced: try await performPlay(source, volume: volume, pan: pan)
        }
    }

    private func performPlay(_ source: SoundSource, volume: Float, pan: Float) async throws(InterfaceError) {
        try InterfaceError.checkCancellation()
        let buffer = try loadBuffer(for: source)
        let index = try acquireVoice(for: buffer.format)
        let node = voices[index].node
        try Self.driving { try (engine.isRunning ? nil : engine)?.start() }
        try InterfaceError.checkCancellation()
        playbackSequence &+= 1
        let id = playbackSequence
        let (completion, continuation) = AsyncStream.makeStream(of: Void.self)
        voices[index].playback = Voice.Playback(id: id, completion: continuation)
        defer {
            switch voices[index].playback {
            case let active? where active.id == id: voices[index].stop()
            default: ()
            }
        }

        node.volume = volume.isFinite ? min(max(volume, 0), 1) : 1
        node.pan = pan.isFinite ? min(max(pan, -1), 1) : 0
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { continuation.finish() }
        try Self.driving { try node.playAudio() }
        var iterator = completion.makeAsyncIterator()
        _ = await iterator.next(isolation: self)
        try InterfaceError.checkCancellation()
    }

    public func stopAll() {
        voices.indices.forEach { voices[$0].stop() }
        engine.stop()
    }

    public func clearCache() { buffers?.removeAll() }

    private func loadBuffer(for source: SoundSource) throws(InterfaceError) -> AVReadOnlyAudioPCMBuffer {
        switch buffers?.touch(source) {
        case let buffer?: return buffer
        case nil:
            let buffer = try readBuffer(for: source)
            buffers?[source] = buffer
            return buffer
        }
    }

    private func readBuffer(for source: SoundSource) throws(InterfaceError) -> AVReadOnlyAudioPCMBuffer {
        let admits = { [maximumDuration] (frames: Int64, sampleRate: Double) in Double(frames) <= (maximumDuration / .seconds(1) * sampleRate).rounded(.up) }
        switch source {
        case .file(let url):
            let file = try InterfaceError.catching(as: { failure in .soundFile(url, failure as NSError) }, { () throws(any Error) in try AVAudioFile(forReading: url) })
            return switch AVAudioFrameCount(exactly: file.length) {
            case let frameCount? where admits(file.length, file.processingFormat.sampleRate):
                try InterfaceError.catching(as: { failure in .soundFile(url, failure as NSError) }, { () throws(any Error) in try file.read(frameCount: frameCount) })
            default: throw InterfaceError(.soundDuration(source, limit: maximumDuration))
            }
        case .pcm(let clip):
            switch AVAudioFrameCount(exactly: clip.samples.count) {
            case let frameCount? where admits(Int64(clip.samples.count), clip.sampleRate):
                let audio = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1).flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) }
                switch audio {
                case let audio?:
                    audio.frameLength = frameCount
                    switch unsafe audio.mutableChannelData(0) {
                    case .float(var channel): _ = channel.withUnsafeMutableBufferPointer { storage in unsafe storage.update(fromContentsOf: clip.samples) }
                    default: throw InterfaceError(.soundBuffer(clip))
                    }
                    return unsafe AVReadOnlyAudioPCMBuffer(unsafeRetaining: audio)
                case nil: throw InterfaceError(.soundBuffer(clip))
                }
            default: throw InterfaceError(.soundDuration(source, limit: maximumDuration))
            }
        }
    }

    private func acquireVoice(for format: AVAudioFormat) throws(InterfaceError) -> Int {
        let index =
            switch (voices.firstIndex { voice in voice.playback == nil }, voices.count < poolCapacity) {
            case (let available?, _): available
            case (nil, true): attachVoice()
            case (nil, false): evictVoice()
            }
        switch voices[index].format {
        case format: ()
        default:
            voices[index].format = nil
            try Self.driving { try engine.connectNode(voices[index].node, to: engine.mainMixerNode, format: format) }
            voices[index].format = format
        }
        return index
    }

    private func attachVoice() -> Int {
        let node = AVAudioPlayerNode()
        engine.attach(node)
        voices.append(Voice(node: node))
        return voices.count - 1
    }

    private func evictVoice() -> Int {
        let index = voices.indices.min { lhs, rhs in (voices[lhs].playback?.id ?? 0) < (voices[rhs].playback?.id ?? 0) } ?? 0
        voices[index].stop()
        return index
    }

    private static func driving<Value>(_ body: () throws(any Error) -> Value) throws(InterfaceError) -> Value { try InterfaceError.catching(as: { failure in .audioEngine(failure as NSError) }, body) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var hapticGate: HapticGate<ContinuousClock>?
    @Entry public var soundEffectPlayer = SoundEffectPlayer.shared
}

extension View {
    public func hapticGate(_ gate: HapticGate<ContinuousClock>?) -> some View { environment(\.hapticGate, gate) }

    public func soundEffectPlayer(_ player: SoundEffectPlayer) -> some View { environment(\.soundEffectPlayer, player) }

    public func motionSensoryFeedback<Trigger: Equatable>(_ feedback: SensoryFeedback, trigger: Trigger) -> some View { modifier(MotionSensoryFeedbackModifier(feedback: feedback, trigger: trigger)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionSensoryFeedbackModifier<Trigger: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let feedback: SensoryFeedback
    let trigger: Trigger

    func body(content: Content) -> some View { content.sensoryFeedback(feedback, trigger: trigger) { _, _ in policy != .disabled } }
}
