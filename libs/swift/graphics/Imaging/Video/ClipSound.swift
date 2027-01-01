public import AVFoundation
internal import Accelerate
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Containers
internal import CoreAudio
internal import CoreMedia
internal import Encoding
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

final class Soundtrack: AVMutableComposition { var folder: StagingFolder? }

extension ClipSound {
    struct Format {
        let sampleRate: Double
        private let layout: ManagedAudioChannelLayout

        fileprivate init(of streams: [AudioStreamBasicDescription]) {
            let count = streams.lazy.map(\.mChannelsPerFrame).max() ?? 1
            let tag = [kAudioChannelLayoutTag_AAC_5_1, kAudioChannelLayoutTag_Stereo].first { tag in AudioChannelLayoutTag_GetNumberOfChannels(tag) <= count }
            layout = ManagedAudioChannelLayout(tag: tag ?? kAudioChannelLayoutTag_Mono)
            sampleRate = max(8_000, streams.lazy.map(\.mSampleRate).max() ?? 0)
        }

        var settings: [String: Any] {
            var settings: [String: Any] = [AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: layout.numberOfChannels]
            settings[AVChannelLayoutKey] = unsafe layout.tag == kAudioChannelLayoutTag_AAC_5_1 ? layout.withUnsafePointer { pointer in unsafe Data(bytes: pointer, count: layout.sizeInBytes) } : nil
            return settings
        }
    }

    struct Mix {
        let composition: Soundtrack
        let volumes: AVMutableAudioMix
        let format: Format

        func samples(until end: CMTime) throws(RenderingError) -> ClipSamples {
            try RenderingError.bridging(
                as: { _ in .unreadable(nil, as: "a mix of sounds") },
                {
                    let settings = (pcm as [String: Any]).merging(format.settings) { _, stated in stated }
                    let output = AVAssetReaderAudioMixOutput(audioTracks: composition.tracks, audioSettings: settings)
                    output.audioMix = volumes
                    return try output.samples(of: composition, in: CMTimeRange(start: .zero, end: end))
                })
        }
    }

    private struct Piece {
        let sound: ClipSound
        let isBackward: Bool
        let place: Range<Double>
        let sampleRate: Double
        var source: Range<Double>
        var file: (url: URL, track: CMPersistentTrackID)

        func segment(at rate: Double) -> AVCompositionTrackSegment? {
            let (target, own) = (CMTimeRange(place, sampleRate: rate), CMTimeRange(source, sampleRate: sampleRate))
            return target.duration > .zero && own.duration > .zero ? AVCompositionTrackSegment(url: file.url, trackID: file.track, sourceTimeRange: own, targetTimeRange: target) : nil
        }
    }

    private static let rates = 1.0 / 32...32.0
    private static let mostLaps = 1 << 16
    private static let framesPerBlock: AVAudioFrameCount = 1 << 16

    // --- [SLICING]

    private func pieces(over timeline: ImageTimeline, of track: AVAssetTrack, in range: Range<Double>, sampleRate: Double) throws(RenderingError) -> [Piece] {
        let (opens, closes) = ((timeline.drawn.lowerBound - at) / .seconds(1), (timeline.drawn.upperBound - at) / .seconds(1))
        let heard = (from: max(0, opens), to: min(closes, length.map { length in length / .seconds(1) } ?? closes))
        let pace = timeline.shown(timeline.count).seconds / (closes - opens)
        let knots = heard.from < heard.to ? speed.knots(in: heard.from..<heard.to, sampleRate: sampleRate) : []
        return try knots.adjacentPairs().map { from, to throws(RenderingError) -> [Piece] in
            let (first, last) = (start / .seconds(1) + speed.covered(in: from), start / .seconds(1) + speed.covered(in: to))
            let rate = (last - first) / (to - from)
            func moment(_ place: Double) -> Double { ((place == first ? from : place == last ? to : from + (place - first) / rate) - opens) * pace }
            let sources = try Self.rates.contains(abs(rate)) ? sources(from: min(first, last), to: max(first, last), of: range) : []
            return sources.map { place, source in
                let (lower, upper) = (moment(place.lowerBound), moment(place.upperBound))
                return Piece(sound: self, isBackward: rate < 0, place: min(lower, upper)..<max(lower, upper), sampleRate: sampleRate, source: source, file: (url, track.trackID))
            }
        }.flatMap(\.self)
    }

    private func sources(from low: Double, to high: Double, of range: Range<Double>) throws(RenderingError) -> [(place: Range<Double>, source: Range<Double>)] {
        let lap = loop.map { loop in loop / .seconds(1) }
        let ends = lap.map { lap in ((low / lap).rounded(.down), (high / lap).rounded(.up)) } ?? (0, 1)
        let laps = Int(exactly: ends.1 - ends.0) ?? .max
        try RenderingError.require(laps <= Self.mostLaps, .capacity(laps, limit: Self.mostLaps))
        return (0..<max(laps, 1)).compactMap { index in
            let begin = (lap ?? 0) * (ends.0 + Double(index))
            let (from, to) = (max(low, begin + range.lowerBound), min(high, begin + min(range.upperBound, lap ?? range.upperBound)))
            return from < to ? (from..<to, from - begin..<to - begin) : nil
        }
    }

    // --- [REVERSAL]

    private static func reversed(_ pieces: [Piece], of track: AVAssetTrack, in asset: AVURLAsset, storedIn folder: URL) async throws(any Error) -> [Piece] {
        let intervals = RangeSet(pieces.lazy.map(\.source)).ranges
        let grouped = Dictionary(grouping: pieces) { piece in intervals.partitioningIndex { interval in interval.upperBound > piece.source.lowerBound } }
        var turned: [Piece] = []
        try await intervals.indices.async.forEach { index async throws(any Error) in
            let (file, end) = try await backward(track, of: asset, over: intervals[index], in: folder)
            turned.append(
                contentsOf: (grouped[index] ?? []).lazy.map { original in
                    var piece = original
                    (piece.file, piece.source) = (file, max(end - original.source.upperBound, 0)..<max(end - original.source.lowerBound, 0))
                    return piece
                })
        }
        return turned
    }

    private static func backward(
        _ track: AVAssetTrack, of asset: AVURLAsset, over range: Range<Double>, in folder: URL
    ) async throws(any Error) -> (file: (url: URL, track: CMPersistentTrackID), end: Double) {
        let (decoded, url) = (folder.appending(component: "\(UUID().uuidString).caf"), folder.appending(component: "\(UUID().uuidString).caf"))
        defer { _ = Result { try FileManager.default.removeItem(at: decoded) } }
        let heard = CMTimeRange(start: CMTime(.seconds(range.lowerBound)), end: CMTime(.seconds(range.upperBound)))
        let samples = try AVAssetReaderTrackOutput(track: track, outputSettings: pcm).samples(of: asset, in: heard)
        var written: AVAudioFile?
        while let sample = try await samples.next() {
            try RenderingError.checkCancellation()
            try sample.withUnsafeSampleBuffer { buffer throws(any Error) in
                let count = AVAudioFrameCount(buffer.numSamples)
                let format = count > 0 ? buffer.formatDescription.flatMap { description in AVAudioFormat(formatDescription: description) } : nil
                let block = format.flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) }
                written =
                    try block.map { block throws(any Error) in
                        block.frameLength = count
                        try unsafe buffer.copyPCMData(fromRange: 0..<Int(count), into: block.mutableAudioBufferList)
                        let file = try written ?? AVAudioFile(forWriting: decoded, holding: block.format)
                        try file.write(from: block)
                        return file
                    } ?? written
            }
        }
        written.take()?.close()
        let source = try AVAudioFile(forReading: decoded)
        let block = try RenderingError.require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: framesPerBlock), or: .unreadable(asset.url, as: "a sound"))
        let target = try AVAudioFile(forWriting: url, holding: source.processingFormat)
        try stride(from: source.length, to: 0, by: -Int(framesPerBlock)).forEach { end throws(any Error) in
            try RenderingError.checkCancellation()
            let start = max(end - AVAudioFramePosition(framesPerBlock), 0)
            source.framePosition = start
            try source.read(into: block, frameCount: AVAudioFrameCount(end - start))
            try block.reverse()
            try target.write(from: block)
        }
        target.close()
        let turned = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first
        let found = try RenderingError.require(turned, or: .unreadable(asset.url, as: "a sound"))
        let seconds = Double(source.length) / source.processingFormat.sampleRate
        return (file: (url: url, track: found.trackID), end: range.lowerBound + seconds)
    }

    // --- [MIXING]

    static func mix(_ sounds: [Self], over timeline: ImageTimeline, in folder: URL) async throws(RenderingError) -> Mix? {
        var (pieces, streams): ([Piece], [AudioStreamBasicDescription]) = ([], [])
        try sounds.forEach { sound throws(RenderingError) in
            let name = sound.url.lastPathComponent
            try RenderingError.require(sound.speed.isPlayable, .invalid, at: "speed", stating: "\(name): the speed of a sound is no number")
            try RenderingError.require(sound.volume.isFinite && sound.volume >= 0, .invalid, at: "volume", stating: "\(name): a sound plays at a volume of 0 or more")
            try RenderingError.require(sound.loop.map { period in period > .zero } ?? true, .invalid, at: "loop", stating: "\(name): a sound repeats after a time above 0")
        }
        try await sounds.lazy.filter { sound in sound.volume != 0 }.async.forEach { sound async throws(RenderingError) in
            try await RenderingError.bridging(as: { _ in Task.isCancelled ? .cancelled : .unreadable(sound.url, as: "a sound") }) {
                let asset = AVURLAsset(url: sound.url)
                try await asset.loadTracks(withMediaType: .audio).async.forEach { track async throws(any Error) in
                    let (range, descriptions, isEnabled) = try await track.load(.timeRange, .formatDescriptions, .isEnabled)
                    let formats = descriptions.compactMap(\.audioStreamBasicDescription)
                    let rate = formats.lazy.map(\.mSampleRate).filter { rate in rate.isFinite && rate > 0 }.max() ?? Double(ImageTimeline.ticksPerSecond)
                    let found = try isEnabled ? sound.pieces(over: timeline, of: track, in: range.start.seconds..<range.end.seconds, sampleRate: rate) : []
                    let (forward, backward) = found.partitioned(by: \.isBackward)
                    pieces.append(contentsOf: forward)
                    pieces.append(contentsOf: try await reversed(backward, of: track, in: asset, storedIn: folder))
                    streams.append(contentsOf: found.isEmpty ? [] : formats)
                }
            }
        }
        return try joined(pieces, as: Format(of: streams))
    }

    private static func joined(_ pieces: [Piece], as format: Format) throws(RenderingError) -> Mix? {
        let placed = pieces.compactMap { piece in piece.segment(at: format.sampleRate).map { segment in (sound: piece.sound, segment: segment) } }
        let ordered = placed.sorted { one, other in one.segment.timeMapping.target.start < other.segment.timeMapping.target.start }
        let lanes = ordered.reduce(into: [[(sound: ClipSound, segment: AVCompositionTrackSegment)]]()) { lanes, piece in
            let free = lanes.firstIndex { lane in
                let last = lane[lane.count - 1]
                return last.sound.keepsPitch == piece.sound.keepsPitch && last.segment.timeMapping.target.end <= piece.segment.timeMapping.target.start
            }
            lanes.append(contentsOf: free == nil ? [[]] : [])
            lanes[free ?? lanes.count - 1].append(piece)
        }
        let (composition, volumes) = (Soundtrack(), AVMutableAudioMix())
        volumes.inputParameters = try lanes.map { lane throws(RenderingError) in
            let line = try RenderingError.require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid), or: .unreadable(nil, as: "a mix of sounds"))
            line.segments = segments(of: lane.map(\.segment))
            let parameters = AVMutableAudioMixInputParameters(track: line)
            parameters.audioTimePitchAlgorithm = lane[0].sound.keepsPitch ? .spectral : .varispeed
            lane.forEach { piece in parameters.setVolume(piece.sound.volume, at: piece.segment.timeMapping.target.start) }
            return parameters
        }
        return lanes.isEmpty ? nil : Mix(composition: composition, volumes: volumes, format: format)
    }

    private static func segments(of lane: [AVCompositionTrackSegment]) -> [AVCompositionTrackSegment] {
        let ends = [CMTime.zero] + lane.map { segment in segment.timeMapping.target.end }
        return zip(ends, lane).flatMap { end, segment in
            let start = segment.timeMapping.target.start
            return (start > end ? [AVCompositionTrackSegment(timeRange: CMTimeRange(start: end, end: start))] : []) + [segment]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [ClipSound] {
    @MainActor public func playerItem(over timeline: ImageTimeline) async throws(RenderingError) -> AVPlayerItem? {
        try timeline.requireFrames()
        let folder = try StagingFolder()
        return try await ClipSound.mix(self, over: timeline, in: folder.url).map { mix -> AVPlayerItem in
            mix.composition.folder = folder
            let item = AVPlayerItem(asset: mix.composition)
            item.audioMix = mix.volumes
            return item
        }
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

extension CMTimeRange {
    fileprivate init(_ range: Range<Double>, sampleRate: Double) {
        func time(_ seconds: Double) -> CMTime { CMTime(value: CMTimeValue((seconds * sampleRate).rounded()), timescale: CMTimeScale(sampleRate.rounded())) }
        self.init(start: time(range.lowerBound), end: time(range.upperBound))
    }
}

extension AVAudioFile {
    fileprivate convenience init(forWriting url: URL, holding format: AVAudioFormat) throws(any Swift.Error) {
        try self.init(forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }
}

extension AVAudioPCMBuffer {
    fileprivate func reverse() throws(RenderingError) {
        let count = vDSP_Length(frameLength)
        try (0..<Int(format.channelCount)).forEach { channel throws(RenderingError) in
            switch unsafe mutableChannelData(channel) {
            case .float(var samples):
                samples.withUnsafeMutableBufferPointer { buffer in
                    switch buffer.baseAddress {
                    case let base?: unsafe vDSP_vrvrs(base, 1, count)
                    case nil: break
                    }
                }
            default: throw .unmet(.parameters)
            }
        }
    }
}
