public import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Containers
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

    // --- [PIECES]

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
                let ends = [moment(place.lowerBound), moment(place.upperBound)]
                return Piece(sound: self, isBackward: rate < 0, place: min(ends[0], ends[1])..<max(ends[0], ends[1]), sampleRate: sampleRate, source: source, file: (url, track.trackID))
            }
        }.flatMap(\.self)
    }

    private func sources(from low: Double, to high: Double, of range: Range<Double>) throws(RenderingError) -> [(place: Range<Double>, source: Range<Double>)] {
        let lap = loop.map { loop in loop / .seconds(1) }
        let ends = lap.map { lap in ((low / lap).rounded(.down), (high / lap).rounded(.up)) } ?? (0, 1)
        try RenderingError.require(ends.1 - ends.0 <= Double(Self.mostLaps), .capacity(Int(clamping: Int128(ends.1 - ends.0)), limit: Self.mostLaps))
        return stride(from: ends.0, to: max(ends.1, ends.0 + 1), by: 1).compactMap { count in
            let begin = (lap ?? 0) * count
            let (from, to) = (max(low, begin + range.lowerBound), min(high, begin + min(range.upperBound, lap ?? range.upperBound)))
            return from < to ? (from..<to, from - begin..<to - begin) : nil
        }
    }

    // --- [REVERSAL]

    private static func reversed(_ pieces: [Piece], of track: AVAssetTrack, in asset: AVURLAsset, storedIn folder: URL) async throws(any Error) -> [Piece] {
        let intervals = pieces.map(\.source).sorted { one, other in one.lowerBound < other.lowerBound }.reduce(into: [Range<Double>]()) { joined, next in
            let last = joined.last.flatMap { last in next.lowerBound <= last.upperBound ? last : nil }
            joined.removeLast(last == nil ? 0 : 1)
            joined.append(last.map { last in last.lowerBound..<max(last.upperBound, next.upperBound) } ?? next)
        }
        var turned: [Piece] = []
        try await intervals.async.forEach { interval async throws(any Error) in
            let (file, end) = try await backward(track, of: asset, over: interval, in: folder)
            let own = pieces.filter { piece in interval.contains(piece.source.lowerBound) }
            turned.append(
                contentsOf: own.map { piece in
                    var piece = piece
                    (piece.file, piece.source) = (file, max(end - piece.source.upperBound, 0)..<max(end - piece.source.lowerBound, 0))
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
            try sample.withUnsafeSampleBuffer { buffer throws(any Error) in
                let block = try buffer.block()
                let file = try written ?? block.map { block throws(any Error) in try AVAudioFile(forWriting: decoded, holding: block.format) }
                try block.map { block throws(any Error) in try file?.write(from: block) }
                written = file
            }
        }
        written.take()?.close()
        let source = try AVAudioFile(forReading: decoded, commonFormat: .pcmFormatFloat32, interleaved: true)
        let block = try RenderingError.require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: framesPerBlock), or: .unreadable(asset.url, as: "a sound"))
        let target = try AVAudioFile(forWriting: url, holding: source.processingFormat)
        try stride(from: source.length, to: 0, by: -Int(framesPerBlock)).forEach { end throws(any Error) in
            let start = max(end - AVAudioFramePosition(framesPerBlock), 0)
            source.framePosition = start
            try source.read(into: block, frameCount: AVAudioFrameCount(end - start))
            block.reverse()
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
        try await sounds.filter { sound in sound.volume != 0 }.async.forEach { sound async throws(RenderingError) in
            let name = sound.url.lastPathComponent
            try RenderingError.require(sound.speed.isPlayable, .invalid, at: "speed", stating: "\(name): the speed of a sound is no number")
            try RenderingError.require(sound.volume.isFinite && sound.volume > 0, .invalid, at: "volume", stating: "\(name): a sound plays at a volume of 0 or more")
            try RenderingError.require(sound.loop.map { period in period > .zero } ?? true, .invalid, at: "loop", stating: "\(name): a sound repeats after a time above 0")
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
        let (composition, volumes) = (AVMutableComposition(), AVMutableAudioMix())
        volumes.inputParameters = try lanes.map { lane throws(RenderingError) in
            let line = try RenderingError.require(
                composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid), or: .unreadable(nil, as: "a mix of sounds"))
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

private final class MixedItem: AVPlayerItem { fileprivate var folder: StagingFolder? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [ClipSound] {
    @MainActor public func playerItem(over timeline: ImageTimeline) async throws(RenderingError) -> AVPlayerItem? {
        try timeline.requireFrames()
        let folder = try StagingFolder()
        return try await ClipSound.mix(self, over: timeline, in: folder.url).map { mix -> AVPlayerItem in
            let item = MixedItem(asset: mix.composition)
            (item.audioMix, item.folder) = (mix.volumes, folder)
            return item
        }
    }
}

extension CMTimeRange {
    fileprivate init(_ range: Range<Double>, sampleRate: Double) {
        let ends = [range.lowerBound, range.upperBound].map { seconds in CMTime(value: CMTimeValue((seconds * sampleRate).rounded()), timescale: CMTimeScale(sampleRate.rounded())) }
        self.init(start: ends[0], end: ends[1])
    }
}

extension CMSampleBuffer {
    fileprivate func block() throws(any Swift.Error) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(numSamples)
        let format = count > 0 ? formatDescription.flatMap { description in AVAudioFormat(formatDescription: description) } : nil
        let block = format.flatMap { format in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) }
        block?.frameLength = count
        try block.map { block throws(any Swift.Error) in try unsafe copyPCMData(fromRange: 0..<Int(count), into: block.mutableAudioBufferList) }
        return block
    }
}

extension AVAudioFile {
    fileprivate convenience init(forWriting url: URL, holding format: AVAudioFormat) throws(any Swift.Error) {
        try self.init(forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }
}

extension AVAudioPCMBuffer {
    fileprivate func reverse() {
        let (frames, channels, stride) = (Int(frameLength), Int(format.channelCount), stride)
        let samples = unsafe UnsafeMutableBufferPointer(start: floatChannelData?[0], count: frames * stride)
        (0..<frames / 2).forEach { frame in
            (0..<channels).forEach { channel in unsafe samples.swapAt(frame * stride + channel, (frames - 1 - frame) * stride + channel) }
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
