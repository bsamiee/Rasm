import AVFAudio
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
    public typealias Performer = @MainActor (NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime) -> Void

    public nonisolated static var defaultMinimumInterval: Duration { .milliseconds(20) }

    public nonisolated static var defaultPerformer: Performer {
        { pattern, timing in
            NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: timing)
        }
    }

    private let clock: ClockType
    private let minimumInterval: Duration
    private let performer: Performer
    private var lastPerformedAt: ClockType.Instant?

    public init(
        clock: ClockType,
        minimumInterval: Duration = HapticGate.defaultMinimumInterval,
        performer: @escaping Performer = HapticGate.defaultPerformer,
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
        guard policy != .disabled else { return false }
        let now = clock.now
        if let lastPerformedAt, lastPerformedAt.duration(to: now) < minimumInterval {
            return false
        }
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
        performer: @escaping Performer = HapticGate.defaultPerformer,
    ) {
        self.init(clock: ContinuousClock(), minimumInterval: minimumInterval, performer: performer)
    }
}

public actor SoundEffectPlayer {
    public static let shared = SoundEffectPlayer()

    private struct Voice {
        let node: AVAudioPlayerNode
        var format: AVAudioFormat?
        var isBusy = false
        var generation: UInt64 = 0
    }

    private let engine: AVAudioEngine
    private let poolCapacity: Int
    private var voices: [Voice] = []
    private var buffers: [SoundSource: AVAudioPCMBuffer] = [:]

    public init(poolSize: Int = 8) {
        let engine = AVAudioEngine()
        engine.isAutoShutdownEnabled = true
        self.engine = engine
        poolCapacity = max(1, poolSize)
    }

    public func preload(_ source: SoundSource) throws {
        _ = try loadBuffer(for: source)
    }

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0) async throws {
        let buffer = try loadBuffer(for: source)
        let (index, generation) = try acquireVoice(for: buffer.format)
        defer {
            if voices[index].generation == generation {
                voices[index].isBusy = false
            }
        }
        if !engine.isRunning {
            try engine.start()
        }
        let node = voices[index].node
        node.volume = volume.isFinite ? min(max(volume, 0), 1) : 1
        node.pan = pan.isFinite ? min(max(pan, -1), 1) : 0
        try node.playAudio()
        await node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack)
    }

    public func stopAll() {
        voices = voices.map { voice in
            voice.node.stop()
            return Voice(node: voice.node, format: voice.format, isBusy: false, generation: voice.generation &+ 1)
        }
        buffers.removeAll()
        guard engine.isRunning else { return }
        engine.stop()
    }

    private func loadBuffer(for source: SoundSource) throws -> AVAudioPCMBuffer {
        if let cached = buffers[source] {
            return cached
        }
        let buffer: AVAudioPCMBuffer
        switch source {
            case .file(let url):
                let file = try AVAudioFile(forReading: url)
                let frameCount = AVAudioFrameCount(clamping: max(0, file.length))
                guard let allocated = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try file.read(into: allocated)
                buffer = allocated
            case .pcm(let clip):
                guard let format = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1),
                    let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clip.samples.count))
                else {
                    throw CocoaError(.fileReadUnknown)
                }
                allocated.frameLength = AVAudioFrameCount(clip.samples.count)
                copySamples(clip.samples, into: allocated)
                buffer = allocated
        }
        buffers[source] = buffer
        return buffer
    }

    private func acquireVoice(for format: AVAudioFormat) throws -> (index: Int, generation: UInt64) {
        let index =
            voices.firstIndex { voice in !voice.isBusy }
            ?? (voices.count < poolCapacity ? appendVoice() : recycleOldestVoice())
        let voice = voices[index]
        if voice.format != format {
            try engine.connectNode(voice.node, to: engine.mainMixerNode, format: format)
            voices[index].format = format
        }
        voices[index].generation &+= 1
        voices[index].isBusy = true
        return (index, voices[index].generation)
    }

    private func appendVoice() -> Int {
        let node = AVAudioPlayerNode()
        engine.attach(node)
        voices.append(Voice(node: node))
        return voices.count - 1
    }

    private func recycleOldestVoice() -> Int {
        let index = voices.indices.min { lhs, rhs in voices[lhs].generation < voices[rhs].generation } ?? 0
        voices[index].node.stop()
        voices[index].isBusy = false
        return index
    }

    private func copySamples(_ samples: [Float], into buffer: AVAudioPCMBuffer) {
        guard let channelData = unsafe buffer.floatChannelData else { return }
        unsafe channelData[0].update(from: samples, count: samples.count)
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
