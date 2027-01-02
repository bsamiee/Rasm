private import AVFAudio
internal import Concurrency
internal import Containers
internal import Encoding
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private final class ConfigurationObservation {
    private let token: any NSObjectProtocol

    init(of engine: AVAudioEngine, _ changed: @escaping @Sendable () -> Void) {
        token = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in changed() }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

public actor SoundEffectPlayer {
    private struct Voice {
        let node: AVAudioPlayerNode
        var format: AVAudioFormat?
        var playback: (id: UInt64, finish: () -> Void)?

        mutating func stop(playing id: UInt64? = nil) {
            let ended = id == nil || playback?.id == id ? playback.take() : nil
            ended?.finish()
        }
    }

    public static let shared = SoundEffectPlayer()

    private let poolCapacity: Int
    private let maximumDuration: Duration
    private let playsInterfaceSounds: @Sendable () -> Bool
    private lazy var engine = makeEngine()
    private var configurationChange: ConfigurationObservation?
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

    isolated deinit { stopAll() }

    // --- [PLAYBACK]

    public func play(_ source: SoundSource, volume: Float = 1.0, pan: Float = 0.0, policy: Motion.Policy = .system, isContent: Bool = false) async throws(InterfaceError) {
        switch policy {
        case .disabled: ()
        case _ where isContent || playsInterfaceSounds(): try await performPlay(source, volume: volume, pan: pan)
        case .system, .reduced: ()
        }
    }

    public func stopAll() { voices.indices.forEach { voices[$0].stop() } }

    private func performPlay(_ source: SoundSource, volume: Float, pan: Float) async throws(InterfaceError) {
        try InterfaceError.checkCancellation()
        let buffer = try loadBuffer(for: source)
        try InterfaceError.checkCancellation()
        recover()
        let index = try acquireVoice(for: buffer.format)
        let node = voices[index].node
        try Self.driving { try engine.start() }
        playbackSequence &+= 1
        let id = playbackSequence
        let (completion, continuation) = AsyncStream.makeStream(of: Void.self)
        voices[index].playback = (
            id,
            {
                node.stop()
                continuation.finish()
            }
        )
        defer { voices[index].stop(playing: id) }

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
        voices[index].format = voices[index].format == format ? format : nil
        voices[index].format = try Self.driving { try voices[index].format ?? connect(voices[index].node, as: format) }
        return index
    }

    private func connect(_ node: AVAudioPlayerNode, as format: AVAudioFormat) throws(any Error) -> AVAudioFormat {
        try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        return format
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
        configurationChange = ConfigurationObservation(of: engine) { [weak self] in Task { [weak self] in await self?.recover() } }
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

    // --- [BUFFERS]

    public func preload(_ source: SoundSource) throws(InterfaceError) { _ = try loadBuffer(for: source) }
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
            try InterfaceError.require(buffer.frameLength > 0, .invalidSound(source))
            return buffer
        case .pcm(let clip):
            let count = try frameCount(of: source, frames: Double(clip.samples.count), at: clip.sampleRate)
            let format = AVAudioFormat(standardFormatWithSampleRate: clip.sampleRate, channels: 1)
            let audio = try InterfaceError.require(format.flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: count) }, or: .soundBuffer(clip))
            audio.frameLength = count
            switch unsafe audio.mutableChannelData(0) {
            case .float(var channel): channel.updateAll(copying: clip.samples.span)
            default: throw InterfaceError.soundBuffer(clip)
            }
            return unsafe AVReadOnlyAudioPCMBuffer(unsafeRetaining: audio)
        case .synthesized(let recipe):
            try InterfaceError.require(recipe.duration <= maximumDuration, .soundDuration(source, limit: maximumDuration))
            return try readBuffer(for: .pcm(InterfaceError.require(recipe.samples(), or: .invalidSound(source))))
        }
    }

    private func frameCount(of source: SoundSource, frames: Double, at rate: Double) throws(InterfaceError) -> AVAudioFrameCount {
        try InterfaceError.require(rate.positiveFinite != nil && frames > 0, .invalidSound(source))
        let limit = (maximumDuration / .seconds(1) * rate).rounded(.up)
        return try InterfaceError.require(frames <= limit ? AVAudioFrameCount(exactly: frames) : nil, or: .soundDuration(source, limit: maximumDuration))
    }
}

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
        case .some, nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var soundEffectPlayer = SoundEffectPlayer.shared }

extension View { public func soundEffectPlayer(_ player: SoundEffectPlayer) -> some View { environment(\.soundEffectPlayer, player) } }
