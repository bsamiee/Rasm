public import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Containers
internal import CoreMedia
public import Foundation
internal import MemberwiseInit
public import Rendering

// --- [VALUES] --------------------------------------------------------------------------

private let pcm: [String: any Sendable] = [
    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: UInt8.bitWidth * MemoryLayout<Float>.size, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false
]

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ClipSound: Editable, Hashable, Sendable {
    @Init(label: "_") public var url: URL
    public var start: Duration = .zero
    public var speed: ClipSpeed = 1
    public var keepsPitch: Bool = true
    public var volume: Float = 1
    public var loop: Duration? = nil
    public var at: Duration = .zero
    public var length: Duration? = nil
}

extension ClipSound {
    struct Format {
        private static let surround = 6

        let sampleRate: Double
        let channels: Int

        fileprivate init(of streams: [AudioStreamBasicDescription]) {
            let count = Int(streams.map(\.mChannelsPerFrame).max() ?? 1)
            sampleRate = max(8_000, streams.map(\.mSampleRate).max() ?? 0)
            channels = count < Self.surround ? min(count, 2) : Self.surround
        }

        var settings: [String: Any] {
            var settings: [String: Any] = [AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels]
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_5_1
            settings[AVChannelLayoutKey] = channels == Self.surround ? withUnsafeBytes(of: layout) { bytes in unsafe Data(bytes) } : nil
            return settings
        }
    }

    struct Mix {
        let composition: AVMutableComposition
        let volumes: AVMutableAudioMix
        let format: Format

        func samples(until end: CMTime) throws(RenderingError) -> ClipSamples {
            try RenderingError.bridging(
                as: { _ in .unreadable(nil, as: "a mix of sounds") },
                {
                    let settings = (pcm as [String: Any]).merging(format.settings) { _, stated in stated }
                    let output = AVAssetReaderAudioMixOutput(audioTracks: composition.tracks, audioSettings: settings)
                    output.audioMix = volumes
                    return try ClipSamples(output, of: composition, in: CMTimeRange(start: .zero, end: end))
                })
        }
    }

    private struct Piece {
        let sound: ClipSound
        let isBackward: Bool
        let place: Range<Double>
        var source: Range<Double>
        var file: (url: URL, track: CMPersistentTrackID)
    }

    private static let rates = 1.0 / 32...32.0
    private static let slack = 2e-6

    // --- [PIECES]

    private func pieces(over timeline: ImageTimeline, of track: AVAssetTrack, in range: Range<Double>, sampleRate: Double) -> [Piece] {
        let (opens, closes) = ((timeline.drawn.lowerBound - at) / .seconds(1), (timeline.drawn.upperBound - at) / .seconds(1))
        let heard = (from: max(0, opens), to: min(closes, length.map { length in length / .seconds(1) } ?? closes))
        let pace = timeline.shown(timeline.count).seconds / (closes - opens)
        let knots = heard.from < heard.to ? speed.knots(in: heard.from..<heard.to, sampleRate: sampleRate) : []
        return knots.adjacentPairs().flatMap { from, to -> [Piece] in
            let (first, last) = (start / .seconds(1) + speed.covered(in: from), start / .seconds(1) + speed.covered(in: to))
            let rate = (last - first) / (to - from)
            let sources = Self.rates.contains(abs(rate)) ? sources(from: min(first, last), to: max(first, last), of: range) : []
            return sources.map { place, source in
                let ends = [place.lowerBound, place.upperBound].map { place in (from + (place - first) / rate - opens) * pace }
                return Piece(sound: self, isBackward: rate < 0, place: min(ends[0], ends[1])..<max(ends[0], ends[1]), source: source, file: (url, track.trackID))
            }
        }
    }

    private func sources(from low: Double, to high: Double, of range: Range<Double>) -> [(place: Range<Double>, source: Range<Double>)] {
        let lap = loop.map { loop in loop / .seconds(1) }
        let laps = lap.map { lap -> ClosedRange<Int> in
            let (first, last) = (Int((low / lap).rounded(.down)), Int((high / lap).rounded(.down)))
            return first...last
        }
        return (laps ?? 0...0).compactMap { count in
            let begin = (lap ?? 0) * Double(count)
            let (from, to) = (max(low, begin + range.lowerBound), min(high, begin + min(range.upperBound, lap ?? range.upperBound)))
            let isHeard = to - from > Self.slack
            return isHeard ? (from..<to, from - begin..<to - begin) : nil
        }
    }

    private static func backward(_ track: AVAssetTrack, of asset: AVURLAsset, over range: Range<Double>, in folder: URL) async throws(any Error) -> (url: URL, track: CMPersistentTrackID) {
        let heard = CMTimeRange(start: CMTime(.seconds(range.lowerBound)), end: CMTime(.seconds(range.upperBound)))
        let samples = try ClipSamples(AVAssetReaderTrackOutput(track: track, outputSettings: pcm), of: asset, in: heard)
        var chunks: [AVAudioPCMBuffer] = []
        while let sample = try await samples.next() { try sample.withUnsafeSampleBuffer { buffer throws(any Error) in chunks.append(contentsOf: [try buffer.reversed()].compacted()) } }
        let url = folder.appending(component: "\(UUID().uuidString).caf")
        switch chunks.first?.format {
        case let format?:
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            try chunks.reversed().forEach { chunk throws(any Error) in try file.write(from: chunk) }
        case nil: throw RenderingError.unreadable(nil, as: "a sound")
        }
        return (url, try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first?.trackID ?? kCMPersistentTrackID_Invalid)
    }

    // --- [MIXING]

    static func mix(_ sounds: [Self], over timeline: ImageTimeline, in folder: URL) async throws(RenderingError) -> Mix? {
        var (pieces, streams): ([Piece], [AudioStreamBasicDescription]) = ([], [])
        try await sounds.async.forEach { sound async throws(RenderingError) in
            let name = sound.url.lastPathComponent
            try RenderingError.require(sound.speed.isPlayable, .invalid, at: "speed", stating: "\(name): the speed of a sound is no number")
            try RenderingError.require(sound.loop.map { period in period > .zero } ?? true, .invalid, at: "loop", stating: "\(name): a sound repeats after a time above 0")
            try await RenderingError.bridging(as: { _ in Task.isCancelled ? .cancelled : .unreadable(sound.url, as: "a sound") }) {
                let asset = AVURLAsset(url: sound.url)
                try await asset.loadTracks(withMediaType: .audio).async.forEach { track async throws(any Error) in
                    let (range, descriptions, isEnabled) = try await track.load(.timeRange, .formatDescriptions, .isEnabled)
                    let formats = descriptions.compactMap(\.audioStreamBasicDescription)
                    let rate = formats.lazy.map(\.mSampleRate).filter { $0.isFinite && $0 > 0 }.max() ?? Double(ImageTimeline.ticksPerSecond)
                    let found = isEnabled ? sound.pieces(over: timeline, of: track, in: range.start.seconds..<range.end.seconds, sampleRate: rate) : []
                    let (forward, backward) = found.partitioned(by: \.isBackward)
                    pieces.append(contentsOf: forward)
                    switch (backward.map(\.source.lowerBound).min(), backward.map(\.source.upperBound).max()) {
                    case (let low?, let high?):
                        let turned = try await Self.backward(track, of: asset, over: low..<high, in: folder)
                        pieces.append(
                            contentsOf: backward.map { piece in
                                var piece = piece
                                (piece.file, piece.source) = (turned, high - piece.source.upperBound..<high - piece.source.lowerBound)
                                return piece
                            })
                    default: ()
                    }
                    streams.append(contentsOf: found.isEmpty ? [] : formats)
                }
            }
        }
        return try pieces.isEmpty ? nil : joined(pieces, as: Format(of: streams))
    }

    private static func joined(_ pieces: [Piece], as format: Format) throws(RenderingError) -> Mix {
        let lanes = pieces.sorted { left, right in left.place.lowerBound < right.place.lowerBound }.reduce(into: [[Piece]]()) { lanes, piece in
            let opens: Double = piece.place.lowerBound + slack
            let free = lanes.firstIndex { lane in
                let isAlike = lane[0].sound.keepsPitch == piece.sound.keepsPitch
                return isAlike && lane[lane.count - 1].place.upperBound <= opens
            }
            switch free {
            case let free?: lanes[free].append(piece)
            case nil: lanes.append([piece])
            }
        }
        let (composition, volumes) = (AVMutableComposition(), AVMutableAudioMix())
        volumes.inputParameters = try lanes.map { lane throws(RenderingError) in
            switch composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            case let line?:
                line.segments = segments(of: lane)
                let parameters = AVMutableAudioMixInputParameters(track: line)
                parameters.audioTimePitchAlgorithm = lane[0].sound.keepsPitch ? .spectral : .varispeed
                lane.forEach { piece in parameters.setVolume(piece.sound.volume, at: CMTime(.seconds(piece.place.lowerBound))) }
                return parameters
            case nil: throw .unreadable(nil, as: "a mix of sounds")
            }
        }
        return Mix(composition: composition, volumes: volumes, format: format)
    }

    private static func segments(of lane: [Piece]) -> [AVCompositionTrackSegment] {
        lane.reduce(into: (end: CMTime.zero, segments: [AVCompositionTrackSegment]())) { line, piece in
            let start = piece.place.lowerBound - line.end.seconds < slack ? line.end : CMTime(.seconds(piece.place.lowerBound))
            let place = CMTimeRange(start: start, end: CMTime(.seconds(piece.place.upperBound)))
            let source = CMTimeRange(start: CMTime(.seconds(piece.source.lowerBound)), end: CMTime(.seconds(piece.source.upperBound)))
            let gap = start > line.end ? [AVCompositionTrackSegment(timeRange: CMTimeRange(start: line.end, end: start))] : []
            line.segments += gap + [AVCompositionTrackSegment(url: piece.file.url, trackID: piece.file.track, sourceTimeRange: source, targetTimeRange: place)]
            line.end = place.end
        }.segments
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [ClipSound] {
    @MainActor public func playerItem(over timeline: ImageTimeline) async throws(RenderingError) -> AVPlayerItem? {
        try timeline.requireFrames()
        return try await ClipSound.mix(self, over: timeline, in: FileManager.default.temporaryDirectory).map { mix in
            let item = AVPlayerItem(asset: mix.composition)
            item.audioMix = mix.volumes
            return item
        }
    }
}

extension CMSampleBuffer {
    fileprivate func reversed() throws(any Swift.Error) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(numSamples)
        let format = count > 0 ? formatDescription.flatMap { description in AVAudioFormat(formatDescription: description) } : nil
        let chunk = format.flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) }
        chunk?.frameLength = count
        try chunk.map { chunk throws(any Swift.Error) in
            try unsafe copyPCMData(fromRange: 0..<Int(count), into: chunk.mutableAudioBufferList)
            unsafe UnsafeMutableAudioBufferListPointer(chunk.mutableAudioBufferList).forEach { buffer in
                let (samples, channels) = unsafe (UnsafeMutableBufferPointer<Float>(buffer), Int(buffer.mNumberChannels))
                let forward = unsafe Array(samples)
                _ = unsafe samples.update(fromContentsOf: Array(forward.chunks(ofCount: channels).reversed().joined()))
            }
        }
        return chunk
    }
}

extension ClipEncoding.Sound {
    func settings(_ format: ClipSound.Format) -> [String: Any] {
        var settings = format.settings
        switch self {
        case .aac(let bitsPerSecond):
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVSampleRateKey] = min(format.sampleRate, 48_000)
            settings[AVEncoderBitRateKey] = bitsPerSecond
        case .lossless:
            settings[AVFormatIDKey] = kAudioFormatAppleLossless
            settings[AVEncoderBitDepthHintKey] = 24
        }
        return settings
    }
}
