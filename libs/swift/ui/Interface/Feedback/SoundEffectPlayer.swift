private import AVFAudio
internal import Concurrency
internal import Containers
internal import Encoding
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CaseDescription public enum SoundSource: Hashable, Sendable {
    case file(URL)
    case pcm(SoundSamples)
    case synthesized(SoundSynthesis)
}

public struct SoundSamples: Hashable, Sendable {
    public let samples: [Float]
    public let sampleRate: Double

    public init?(samples: [Float], sampleRate: Double) {
        switch sampleRate.positiveFinite {
        case let rate? where !samples.isEmpty && samples.allSatisfy(\.isFinite):
            self.samples = samples
            self.sampleRate = rate
        default: return nil
        }
    }
}

public actor SoundEffectPlayer {
    private struct Voice {
        let node: AVAudioPlayerNode
        var format: AVAudioFormat?
        var playback: (id: UInt64, completion: AsyncStream<Void>.Continuation)?

        mutating func stop() {
            let active = playback.take()
            node.stop()
            active?.completion.finish()
        }
    }

    public static let shared = SoundEffectPlayer()

    private let poolCapacity: Int
    private let maximumDuration: Duration
    private let playsInterfaceSounds: @Sendable () -> Bool
    private lazy var engine = makeEngine()
    private var configurationChange: (any NSObjectProtocol)?
    private var voices: [Voice] = []
    private var playbackSequence: UInt64 = 0
    private var buffers: BoundedCache<SoundSource, AVReadOnlyAudioPCMBuffer>

    public init(
        poolSize: Int = 8, maximumDuration: Duration = .seconds(10), maximumCacheCount: Int = 32,
        playsInterfaceSounds: @escaping @Sendable () -> Bool = { UserDefaults.standard.object(forKey: "com.apple.sound.uiaudio.enabled") as? Bool ?? true }
    ) {
        poolCapacity = max(1, poolSize)
        self.maximumDuration = max(.zero, maximumDuration)
        self.playsInterfaceSounds = playsInterfaceSounds
        buffers = BoundedCache(capacity: maximumCacheCount)
    }

    isolated deinit {
        [configurationChange].compactMap(\.self).forEach { NotificationCenter.default.removeObserver($0) }
        voices.indices.forEach { voices[$0].stop() }
    }

    public func preload(_ source: SoundSource) throws(InterfaceError) { _ = try loadBuffer(for: source) }

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0, policy: Motion.Policy = .system, isContent: Bool = false) async throws(InterfaceError) {
        switch (policy, isContent || playsInterfaceSounds()) {
        case (.disabled, _), (_, false): ()
        case (.system, true), (.reduced, true): try await performPlay(source, volume: volume, pan: pan)
        }
    }

    // --- [PLAYBACK]

    private func performPlay(_ source: SoundSource, volume: Float, pan: Float) async throws(InterfaceError) {
        try InterfaceError.checkCancellation()
        let buffer = try loadBuffer(for: source)
        try InterfaceError.checkCancellation()
        recover()
        let index = try acquireVoice(for: buffer.format)
        let node = voices[index].node
        try Self.driving { try (engine.isRunning ? nil : engine)?.start() }
        playbackSequence &+= 1
        let id = playbackSequence
        let (completion, continuation) = AsyncStream.makeStream(of: Void.self)
        voices[index].playback = (id, continuation)
        defer {
            switch voices[index].playback?.id {
            case id?: voices[index].stop()
            case .some, nil: ()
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

    private func acquireVoice(for format: AVAudioFormat) throws(InterfaceError) -> Int {
        let idle = voices.indices.filter { voices[$0].playback == nil }
        let index = idle.first { voices[$0].format == format } ?? idle.first ?? (voices.count < poolCapacity ? attachVoice() : evictVoice())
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

    private func makeEngine() -> AVAudioEngine {
        let engine = AVAudioEngine()
        engine.isAutoShutdownEnabled = true
        configurationChange = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Task { [weak self] in await self?.recover() }
        }
        return engine
    }

    private func recover() {
        let stopped = engine.isRunning ? 0..<0 : voices.indices
        stopped.forEach { index in
            voices[index].stop()
            voices[index].format = nil
        }
    }

    private static func driving<Value>(_ body: () throws(any Error) -> Value) throws(InterfaceError) -> Value {
        try InterfaceError.catching(body()) { (failure: any Error) in .audioEngine(failure as NSError) }
    }

    public func stopAll() { voices.indices.forEach { voices[$0].stop() } }

    // --- [BUFFERS]

    public func clearCache() { buffers.removeAll() }

    private func loadBuffer(for source: SoundSource) throws(InterfaceError) -> AVReadOnlyAudioPCMBuffer {
        try buffers.value(forKey: source) { () throws(InterfaceError) in try readBuffer(for: source) }
    }

    private func readBuffer(for source: SoundSource) throws(InterfaceError) -> AVReadOnlyAudioPCMBuffer {
        switch source {
        case .file(let url):
            let file = try InterfaceError.catching(AVAudioFile(forReading: url)) { (failure: any Error) in .soundFile(url, failure as NSError) }
            let count = try frameCount(of: source, frames: Double(file.length), at: file.processingFormat.sampleRate)
            let buffer = try InterfaceError.catching(file.read(frameCount: count)) { (failure: any Error) in .soundFile(url, failure as NSError) }
            return switch buffer.frameLength {
            case 0: throw InterfaceError.invalidSound(source)
            default: buffer
            }
        case .pcm(let clip):
            let count = try frameCount(of: source, frames: Double(clip.samples.count), at: clip.sampleRate)
            let audio = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1).flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) }
            switch audio {
            case let audio?:
                audio.frameLength = count
                switch unsafe audio.mutableChannelData(0) {
                case .float(var channel): channel.updateAll(copying: clip.samples.span)
                default: throw InterfaceError.soundBuffer(clip)
                }
                return unsafe AVReadOnlyAudioPCMBuffer(unsafeRetaining: audio)
            case nil: throw InterfaceError.soundBuffer(clip)
            }
        case .synthesized(let recipe):
            let clip =
                switch recipe.duration {
                case ...maximumDuration: recipe.samples()
                default: throw InterfaceError.soundDuration(source, limit: maximumDuration)
                }
            return switch clip {
            case let clip?: try readBuffer(for: .pcm(clip))
            case nil: throw InterfaceError.invalidSound(source)
            }
        }
    }

    private func frameCount(of source: SoundSource, frames: Double, at rate: Double) throws(InterfaceError) -> AVAudioFrameCount {
        switch AVAudioFrameCount(exactly: frames) {
        case let count? where count > 0 && frames <= (maximumDuration / .seconds(1) * rate).rounded(.up): count
        case .some, nil: throw frames > 0 ? InterfaceError.soundDuration(source, limit: maximumDuration) : .invalidSound(source)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var soundEffectPlayer = SoundEffectPlayer.shared }

extension View { public func soundEffectPlayer(_ player: SoundEffectPlayer) -> some View { environment(\.soundEffectPlayer, player) } }
