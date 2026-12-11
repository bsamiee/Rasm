private import AVFAudio
public import AppKit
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
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0, samples.allSatisfy(\.isFinite) else {
            return nil
        }
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class HapticGate<ClockType: Clock<Duration>> {
    public nonisolated static var defaultMinimumInterval: Duration { .milliseconds(20) }

    public nonisolated static var defaultPerformer: @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void {
        { pattern, timing in
            NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: timing)
        }
    }

    private let clock: ClockType
    private let minimumInterval: Duration
    private let performer: @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void
    private var lastPerformedAt: ClockType.Instant?

    public init(
        clock: ClockType,
        minimumInterval: Duration = HapticGate.defaultMinimumInterval,
        performer: @escaping @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void = HapticGate.defaultPerformer,
    ) {
        self.minimumInterval = max(.zero, minimumInterval)
        self.clock = clock
        self.performer = performer
    }

    @discardableResult
    public func trigger(
        _ pattern: NSHapticFeedbackManager.FeedbackPattern = .alignment,
        timing: NSHapticFeedbackManager.PerformanceTime = .default,
        policy: MotionPolicy = .system,
    ) -> Bool {
        let now = clock.now
        guard policy != .disabled, lastPerformedAt.map({ last in last.duration(to: now) >= minimumInterval }) ?? true else { return false }
        lastPerformedAt = now
        performer(pattern, timing)
        return true
    }

    public func reset() {
        lastPerformedAt = nil
    }
}

extension HapticGate where ClockType == ContinuousClock {
    public static let shared = HapticGate()

    public convenience init(
        minimumInterval: Duration = HapticGate.defaultMinimumInterval,
        performer: @escaping @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void = HapticGate.defaultPerformer,
    ) {
        self.init(clock: ContinuousClock(), minimumInterval: minimumInterval, performer: performer)
    }
}

public actor SoundEffectPlayer {
    public static let shared = SoundEffectPlayer()

    private struct Voice {
        let node: AVAudioPlayerNode
        var format: AVAudioFormat?
        var playback: UInt64?
    }

    private let engine: AVAudioEngine
    private let poolCapacity: Int
    private let maximumDuration: Duration
    private let maximumCacheCount: Int
    private var voices: [Voice] = []
    private var playbackSequence: UInt64 = 0
    private var buffers: [(source: SoundSource, buffer: AVReadOnlyAudioPCMBuffer)] = []

    public init(poolSize: Int = 8, maximumDuration: Duration = .seconds(10), maximumCacheCount: Int = 32) {
        let engine = AVAudioEngine()
        engine.isAutoShutdownEnabled = true
        self.engine = engine
        poolCapacity = max(1, poolSize)
        self.maximumDuration = max(.zero, maximumDuration)
        self.maximumCacheCount = max(0, maximumCacheCount)
    }

    public func preload(_ source: SoundSource) throws {
        _ = try loadBuffer(for: source)
    }

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0) async throws {
        let buffer = try loadBuffer(for: source)
        let index = try acquireVoice(for: buffer.format)
        let playback = playbackSequence
        defer {
            if voices[index].playback == playback {
                voices[index].playback = nil
            }
        }
        if !engine.isRunning {
            try engine.start()
        }
        let node = voices[index].node
        node.volume = volume.isFinite ? min(max(volume, 0), 1) : 1
        node.pan = pan.isFinite ? min(max(pan, -1), 1) : 0
        try node.playAudio()
        await withCheckedContinuation { continuation in
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { continuation.resume() }
        }
    }

    public func stopAll() {
        for index in voices.indices {
            voices[index].node.stop()
            voices[index].playback = nil
        }
        guard engine.isRunning else { return }
        engine.stop()
    }

    public func clearCache() {
        buffers.removeAll()
    }

    private func loadBuffer(for source: SoundSource) throws -> AVReadOnlyAudioPCMBuffer {
        if let index = buffers.firstIndex(where: { entry in entry.source == source }) {
            let entry = buffers.remove(at: index)
            buffers.append(entry)
            return entry.buffer
        }
        let seconds = maximumDuration / .seconds(1)
        let buffer: AVReadOnlyAudioPCMBuffer
        switch source {
            case .file(let url):
                let file = try AVAudioFile(forReading: url)
                let length = file.length
                guard Double(length) <= (seconds * file.processingFormat.sampleRate).rounded(.up),
                    let frameCount = AVAudioFrameCount(exactly: length)
                else { throw CocoaError(.fileReadTooLarge) }
                buffer = try file.read(frameCount: frameCount)
            case .pcm(let clip):
                guard Double(clip.samples.count) <= (seconds * clip.sampleRate).rounded(.up),
                    let frameCount = AVAudioFrameCount(exactly: clip.samples.count)
                else { throw CocoaError(.fileReadTooLarge) }
                guard let format = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1),
                    let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
                else {
                    throw CocoaError(.fileReadUnknown)
                }
                allocated.frameLength = frameCount
                switch unsafe allocated.mutableChannelData(0) {
                    case .float(var channel):
                        for index in clip.samples.indices { channel[index] = clip.samples[index] }
                    default:
                        throw CocoaError(.fileReadUnknown)
                }
                buffer = unsafe AVReadOnlyAudioPCMBuffer(unsafeRetaining: allocated)
        }
        guard maximumCacheCount > 0 else { return buffer }
        buffers.removeFirst(max(0, buffers.count - maximumCacheCount + 1))
        buffers.append((source: source, buffer: buffer))
        return buffer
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
                index = voices.indices.min { lhs, rhs in (voices[lhs].playback ?? 0) < (voices[rhs].playback ?? 0) } ?? 0
                voices[index].node.stop()
                voices[index].playback = nil
        }
        let voice = voices[index]
        if voice.format != format {
            try engine.connectNode(voice.node, to: engine.mainMixerNode, format: format)
            voices[index].format = format
        }
        playbackSequence &+= 1
        voices[index].playback = playbackSequence
        return index
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionSensoryFeedback<Trigger: Equatable>(
        _ feedback: SensoryFeedback,
        trigger: Trigger,
    ) -> some View {
        modifier(MotionSensoryFeedbackModifier(feedback: feedback, trigger: trigger))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionSensoryFeedbackModifier<Trigger: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let feedback: SensoryFeedback
    let trigger: Trigger

    func body(content: Content) -> some View {
        content.sensoryFeedback(feedback, trigger: trigger) { _, _ in
            policy != .disabled
        }
    }
}
