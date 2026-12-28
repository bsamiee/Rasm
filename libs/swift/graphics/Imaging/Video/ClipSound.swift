internal import AVFoundation
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreMedia
public import Foundation
internal import MemberwiseInit
internal import Rendering

// --- [VALUES] --------------------------------------------------------------------------

private let surround = 6
private let fastestAAC = 48_000.0

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ClipSound: Sendable {
    @Init(label: "_") public var url: URL
    public var start: Duration = .zero
    public var speed: Double = 1
    public var volume: Float = 1
    public var loop: Duration? = nil
}

extension ClipSound {
    private struct Piece {
        let source: Range<Duration>
        let place: Duration
    }

    struct Format {
        var sampleRate = 8_000.0
        var channels = 1

        var settings: [String: Any] {
            var settings: [String: Any] = [AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels]
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_5_1
            settings[AVChannelLayoutKey] = channels == surround ? unsafe withUnsafeBytes(of: layout) { bytes in unsafe Data(bytes) } : nil
            return settings
        }

        fileprivate func covering(_ other: AudioStreamBasicDescription?) -> Self {
            let count = max(channels, Int(other?.mChannelsPerFrame ?? 0))
            return Self(sampleRate: max(sampleRate, other?.mSampleRate ?? 0), channels: count < surround ? min(count, 2) : surround)
        }
    }

    // --- [MIXING]

    private func pieces(over timeline: ImageTimeline, in track: Range<Duration>) -> [Piece] {
        let first = start + timeline.firstPass * speed
        let last = first + timeline.span * speed
        let laps = loop.map { period in Int((first / period).rounded(.down))...Int((last / period).rounded(.down)) } ?? 0...0
        return laps.compactMap { lap in
            let begin = (loop ?? .zero) * lap
            let (from, to) = (max(first, begin + track.lowerBound), min(last, begin + min(track.upperBound, loop ?? track.upperBound)))
            return from < to ? Piece(source: from - begin..<to - begin, place: from - first) : nil
        }
    }

    static func mixed(_ sounds: [Self], over timeline: ImageTimeline) async throws(RenderingError) -> (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, format: Format)? {
        let composition = AVMutableComposition()
        var (lines, format): ([AVMutableAudioMixInputParameters], Format) = ([], Format())
        try await sounds.async.forEach { sound async throws(RenderingError) in
            try sound.requirePlayable()
            try await RenderingError.bridging(as: { _ in Task.isCancelled ? .cancelled : .unreadable(sound.url, as: "a sound") }) {
                let tracks = try await AVURLAsset(url: sound.url).loadTracks(withMediaType: .audio)
                try await tracks.async.forEach { track async throws(any Error) in
                    let (range, descriptions, isEnabled) = try await track.load(.timeRange, .formatDescriptions, .isEnabled)
                    let pieces = isEnabled ? sound.pieces(over: timeline, in: .seconds(range.start.seconds)..<(.seconds(range.end.seconds))) : []
                    switch pieces.isEmpty ? nil : composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    case let line?:
                        _ = try pieces.map { piece in
                            try line.insertTimeRange(CMTimeRange(start: CMTime(piece.source.lowerBound), end: CMTime(piece.source.upperBound)), of: track, at: CMTime(piece.place))
                        }
                        let held = pieces.map { piece in piece.place + (piece.source.upperBound - piece.source.lowerBound) }.max() ?? .zero
                        let pace = timeline.shown(timeline.count).seconds / (timeline.span * sound.speed / .seconds(1))
                        let length = abs(pace - 1) > 1e-9 ? CMTime(held * pace) : nil
                        _ = length.map { length in line.scaleTimeRange(CMTimeRange(start: .zero, duration: CMTime(held)), toDuration: length) }
                        let volume = AVMutableAudioMixInputParameters(track: line)
                        volume.setVolume(sound.volume, at: .zero)
                        lines.append(volume)
                        format = format.covering(descriptions.first?.audioStreamBasicDescription)
                    case nil: ()
                    }
                }
            }
        }
        return try await lines.isEmpty ? nil : reader(of: composition, mixing: lines, as: format, until: timeline.shown(timeline.count))
    }

    private static func reader(
        of composition: AVMutableComposition, mixing lines: [AVMutableAudioMixInputParameters], as format: Format, until end: CMTime
    ) async throws(RenderingError) -> (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, format: Format) {
        try await RenderingError.bridging(as: { _ in .unreadable(nil, as: "a mix of sounds") }) {
            let samples: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: Float.bitWidth, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
            ]
            let output = AVAssetReaderAudioMixOutput(audioTracks: try await composition.loadTracks(withMediaType: .audio), audioSettings: samples.merging(format.settings) { _, stated in stated })
            let mix = AVMutableAudioMix()
            mix.inputParameters = lines
            output.audioMix = mix
            let reader = try AVAssetReader(asset: composition)
            reader.timeRange = CMTimeRange(start: .zero, duration: end)
            return (reader, output, format)
        }
    }

    private func requirePlayable() throws(RenderingError) {
        switch (speed.isFinite && speed > 0, loop.map { period in period > .zero } ?? true) {
        case (true, true): ()
        case (false, _): throw .refused(RenderingError.Refusal(.invalid, at: "speed", stating: "\(url.lastPathComponent): a sound plays forward, at a speed above 0"))
        case (_, false): throw .refused(RenderingError.Refusal(.invalid, at: "loop", stating: "\(url.lastPathComponent): a sound repeats after a time above 0"))
        }
    }
}

extension ClipEncoding.Sound {
    func settings(_ format: ClipSound.Format) -> [String: Any] {
        var settings = format.settings
        switch self {
        case .aac(let bitsPerSecond):
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVSampleRateKey] = min(format.sampleRate, fastestAAC)
            settings[AVEncoderBitRateKey] = bitsPerSecond
        case .lossless:
            settings[AVFormatIDKey] = kAudioFormatAppleLossless
            settings[AVEncoderBitDepthHintKey] = 24
        }
        return settings
    }
}
