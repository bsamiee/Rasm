public import AVFoundation
internal import Accelerate
internal import Algorithms
internal import AsyncAlgorithms
internal import AudioToolbox
internal import Concurrency
public import Containers
internal import CoreMedia
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import Rendering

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
    fileprivate final class Soundtrack: AVMutableComposition { var folder: StagingFolder? }

    struct Format {
        private(set) var sampleRate: Double
        private let layout: AVAudioChannelLayout

        fileprivate init(of descriptions: [CMFormatDescription]) throws(RenderingError) {
            let streams = descriptions.compactMap(\.audioStreamBasicDescription)
            let channels = try RenderingError.require(streams.lazy.map(\.mChannelsPerFrame).max(), or: .unmet(.requiredInput))
            try RenderingError.require((1...UInt32(UInt16.max)).contains(channels), .parameters)
            let tag =
                switch channels {
                case 1: kAudioChannelLayoutTag_Mono
                case 2: kAudioChannelLayoutTag_Stereo
                default: kAudioChannelLayoutTag_DiscreteInOrder | channels
                }
            let declared = descriptions.lazy.compactMap { description in description.audioChannelLayout == nil ? nil : AVAudioFormat(formatDescription: description)?.channelLayout }.first { layout in
                layout.channelCount == channels
            }
            layout = try RenderingError.require(declared ?? AVAudioChannelLayout(layoutTag: tag), or: .unmet(.parameters))
            sampleRate = try RenderingError.require(streams.lazy.map(\.mSampleRate).filter { rate in (1...Double(CMTimeScale.max)).contains(rate) }.max(), or: .unmet(.parameters))
        }

        fileprivate func mixing(_ other: Self) -> Self {
            let discrete = layout.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | layout.channelCount)
            var mix = other.layout.channelCount > layout.channelCount || other.layout.channelCount == layout.channelCount && discrete ? other : self
            mix.sampleRate = max(sampleRate, other.sampleRate)
            return mix
        }

        fileprivate var pcm: AVAudioFormat { AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: true, channelLayout: layout) }
    }

    struct Mix {
        fileprivate let composition: Soundtrack
        fileprivate let volumes: AVMutableAudioMix
        let format: Format

        func samples(until end: CMTime) throws(RenderingError) -> ClipSamples {
            try RenderingError.bridging(
                as: { _ in .unreadable(nil, as: "a mix of sounds") },
                {
                    let output = AVAssetReaderAudioMixOutput(audioTracks: composition.tracks, audioSettings: format.pcm.settings)
                    output.audioMix = volumes
                    return try output.samples(of: composition, in: CMTimeRange(start: .zero, end: end))
                })
        }
    }

    private struct Piece {
        let keepsPitch: Bool
        let volume: Float
        let isBackward: Bool
        let place: Range<Double>
        var source: Range<CMTime>
        var file: (url: URL, track: CMPersistentTrackID)

        func segment(at rate: Double) -> AVCompositionTrackSegment? {
            let (target, own) = (CMTimeRange(place, sampleRate: rate), CMTimeRange(start: source.lowerBound, end: source.upperBound))
            return target.duration > .zero && own.duration > .zero ? AVCompositionTrackSegment(url: file.url, trackID: file.track, sourceTimeRange: own, targetTimeRange: target) : nil
        }
    }

    private static let rates = 1.0 / 32...32.0
    private static let mostLaps = 1 << 16
    private static let framesPerBlock: AVAudioFrameCount = 1 << 16

    // --- [SLICING] ---------------------------------------------------------------------

    private func pieces(over timeline: ImageTimeline, of track: AVAssetTrack, in range: Range<Double>, sampleRate: Double) throws(RenderingError) -> [Piece] {
        let (opens, closes) = ((timeline.drawn.lowerBound - at) / .seconds(1), (timeline.drawn.upperBound - at) / .seconds(1))
        let heard = (from: max(0, opens), to: min(closes, length.map { length in length / .seconds(1) } ?? closes))
        let pace = timeline.shown(timeline.count).seconds / (closes - opens)
        let knots = heard.from < heard.to ? speed.knots(in: heard.from..<heard.to, sampleRate: sampleRate) : []
        return try knots.adjacentPairs().map { from, to throws(RenderingError) -> [Piece] in
            try RenderingError.checkCancellation()
            let (first, last) = (start / .seconds(1) + speed.covered(in: from), start / .seconds(1) + speed.covered(in: to))
            let rate = (last - first) / (to - from)
            func moment(_ place: Double) -> Double { ((place == first ? from : place == last ? to : from + (place - first) / rate) - opens) * pace }
            let sources = try Self.rates.contains(abs(rate)) ? sources(from: min(first, last), to: max(first, last), of: range) : []
            return sources.compactMap { place, source in
                let (lower, upper) = (moment(place.lowerBound), moment(place.upperBound))
                let span = CMTimeRange(source, sampleRate: sampleRate)
                return span.duration > .zero
                    ? Piece(keepsPitch: keepsPitch, volume: volume, isBackward: rate < 0, place: min(lower, upper)..<max(lower, upper), source: span.start..<span.end, file: (url, track.trackID)) : nil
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

    // --- [REVERSAL] --------------------------------------------------------------------

    private static func reversed(_ pieces: [Piece], of track: AVAssetTrack, in asset: AVURLAsset, as format: Format, storedIn folder: URL) async throws(any Error) -> [Piece] {
        let intervals = RangeSet(pieces.lazy.map(\.source)).ranges
        let grouped = Dictionary(grouping: pieces) { piece in intervals.partitioningIndex { interval in interval.upperBound > piece.source.lowerBound } }
        var turned: [Piece] = []
        try await intervals.indices.async.forEach { index async throws(any Error) in
            let (file, end) = try await backward(track, of: asset, as: format, over: intervals[index], in: folder)
            turned.append(
                contentsOf: (grouped[index] ?? []).lazy.map { original in
                    var piece = original
                    (piece.file, piece.source) = (file, max(end - original.source.upperBound, .zero)..<max(end - original.source.lowerBound, .zero))
                    return piece
                })
        }
        return turned
    }

    private static func backward(
        _ track: AVAssetTrack, of asset: AVURLAsset, as format: Format, over range: Range<CMTime>, in folder: URL
    ) async throws(any Error) -> (file: (url: URL, track: CMPersistentTrackID), end: CMTime) {
        let (decoded, url) = (folder.appending(component: "\(UUID().uuidString).caf"), folder.appending(component: "\(UUID().uuidString).caf"))
        try RenderingError.checkCancellation()
        let heard = CMTimeRange(start: range.lowerBound, end: range.upperBound)
        let decodedFormat = format.pcm
        let samples = try AVAssetReaderTrackOutput(track: track, outputSettings: decodedFormat.settings).samples(of: asset, in: heard)
        let written = try AVAudioFile(forWriting: decoded, settings: decodedFormat.settings, commonFormat: decodedFormat.commonFormat, interleaved: decodedFormat.isInterleaved)
        let decodedBlock = try RenderingError.require(AVAudioPCMBuffer(pcmFormat: decodedFormat, frameCapacity: framesPerBlock), or: .unreadable(asset.url, as: "a sound"))
        while let sample = try await samples.next() {
            let buffer = try RenderingError.require(CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample), or: .unreadable(asset.url, as: "a sound"))
            try (0..<buffer.sampleCount).chunks(ofCount: Int(framesPerBlock)).forEach { frames throws(any Error) in
                try RenderingError.checkCancellation()
                decodedBlock.frameLength = AVAudioFrameCount(frames.count)
                try unsafe buffer.copyPCMData(fromRange: frames, into: decodedBlock.mutableAudioBufferList)
                try written.write(from: decodedBlock)
            }
        }
        written.close()
        let source = try AVAudioFile(forReading: decoded)
        try FileManager.default.removeItem(at: decoded)
        let length = source.length
        let block = try RenderingError.require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: framesPerBlock), or: .unreadable(asset.url, as: "a sound"))
        let target = try AVAudioFile(forWriting: url, settings: decodedFormat.settings)
        try stride(from: length, to: 0, by: -Int(framesPerBlock)).forEach { end throws(any Error) in
            try RenderingError.checkCancellation()
            let start = max(end - AVAudioFramePosition(framesPerBlock), 0)
            let frames = AVAudioFrameCount(end - start)
            source.framePosition = start
            try source.read(into: block, frameCount: frames)
            try RenderingError.require(block.frameLength == frames, .unreadable(asset.url, as: "a sound"))
            try block.reverse()
            try target.write(from: block)
        }
        source.close()
        target.close()
        try RenderingError.checkCancellation()
        let turned = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first
        let found = try RenderingError.require(turned, or: .unreadable(asset.url, as: "a sound"))
        return (file: (url: url, track: found.trackID), end: heard.start + CMTime(value: length, timescale: CMTimeScale(format.sampleRate.rounded())))
    }

    // --- [MIXING] ----------------------------------------------------------------------

    @concurrent static func mix(_ sounds: [Self], over timeline: ImageTimeline, in folder: URL) async throws(RenderingError) -> sending Mix? {
        try RenderingError.checkCancellation()
        var pieces: [Piece] = []
        var format: Format?
        try sounds.forEach { sound throws(RenderingError) in
            let name = sound.url.lastPathComponent
            try RenderingError.require(sound.speed.isPlayable, .invalid, at: "speed", stating: "\(name): the speed of a sound is no number")
            try RenderingError.require(sound.volume.isFinite && sound.volume >= 0, .invalid, at: "volume", stating: "\(name): a sound plays at a volume of 0 or more")
            try RenderingError.require(sound.loop.map { period in period > .zero } ?? true, .invalid, at: "loop", stating: "\(name): a sound repeats after a time above 0")
        }
        let sources = OrderedDictionary(grouping: sounds.lazy.filter { sound in sound.volume != 0 }, by: \.url)
        try await sources.elements.async.forEach { url, edits async throws(RenderingError) in
            try RenderingError.checkCancellation()
            try await RenderingError.bridging(as: { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a sound") }) {
                let asset = AVURLAsset(url: url)
                try await asset.loadTracks(withMediaType: .audio).async.filter { track in try await track.load(.isEnabled) }.forEach { track async throws(any Error) in
                    let (range, descriptions) = try await track.load(.timeRange, .formatDescriptions)
                    let stream = try Format(of: descriptions)
                    let found = try edits.flatMap { sound in try sound.pieces(over: timeline, of: track, in: range.start.seconds..<range.end.seconds, sampleRate: stream.sampleRate) }
                    let (forward, backward) = found.partitioned(by: \.isBackward)
                    pieces.append(contentsOf: forward)
                    pieces.append(contentsOf: try await reversed(backward, of: track, in: asset, as: stream, storedIn: folder))
                    format = found.isEmpty ? format : format?.mixing(stream) ?? stream
                }
            }
        }
        try RenderingError.checkCancellation()
        return try format.flatMap { format throws(RenderingError) in try joined(pieces, as: format) }
    }

    private static func joined(_ pieces: [Piece], as format: Format) throws(RenderingError) -> Mix? {
        let placed = pieces.compactMap { piece in piece.segment(at: format.sampleRate).map { segment in (keepsPitch: piece.keepsPitch, volume: piece.volume, segment: segment) } }
        let ordered = placed.sorted { one, other in one.segment.timeMapping.target.start < other.segment.timeMapping.target.start }
        let lanes = ordered.reduce(into: [[(keepsPitch: Bool, volume: Float, segment: AVCompositionTrackSegment)]]()) { lanes, piece in
            let free = lanes.firstIndex { lane in
                let last = lane[lane.count - 1]
                return last.keepsPitch == piece.keepsPitch && last.segment.timeMapping.target.end <= piece.segment.timeMapping.target.start
            }
            lanes.append(contentsOf: free == nil ? [[]] : [])
            lanes[free ?? lanes.count - 1].append(piece)
        }
        let (composition, volumes) = (Soundtrack(), AVMutableAudioMix())
        volumes.inputParameters = try lanes.map { lane throws(RenderingError) in
            let line = try RenderingError.require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid), or: .unreadable(nil, as: "a mix of sounds"))
            line.segments = segments(of: lane.map(\.segment))
            let parameters = AVMutableAudioMixInputParameters(track: line)
            parameters.audioTimePitchAlgorithm = lane[0].keepsPitch ? .spectral : .varispeed
            lane.lazy.chunked(on: \.volume).forEach { volume, pieces in parameters.setVolume(volume, at: pieces[pieces.startIndex].segment.timeMapping.target.start) }
            return parameters
        }
        return lanes.isEmpty ? nil : Mix(composition: composition, volumes: volumes, format: format)
    }

    private static func segments(of lane: [AVCompositionTrackSegment]) -> [AVCompositionTrackSegment] {
        let ends = chain(CollectionOfOne(CMTime.zero), lane.lazy.map { segment in segment.timeMapping.target.end })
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
    private static let aacRates: [AudioValueRange] = {
        var codec = kAudioFormatMPEG4AAC
        let property = kAudioFormatProperty_AvailableEncodeSampleRates
        let size = UInt32(MemoryLayout.size(ofValue: codec))
        var bytes: UInt32 = 0
        let status = unsafe AudioFormatGetPropertyInfo(property, size, &codec, &bytes)
        let count = status == noErr ? Int(bytes) / MemoryLayout<AudioValueRange>.stride : 0
        return unsafe Array(unsafeUninitializedCapacity: count) { rates, initialized in
            let read = unsafe count > 0 && AudioFormatGetProperty(property, size, &codec, &bytes, rates.baseAddress) == noErr
            initialized = read ? Int(bytes) / MemoryLayout<AudioValueRange>.stride : 0
        }
    }()

    func settings(_ format: ClipSound.Format) -> [String: Any] {
        var settings = format.pcm.settings.filter { key, _ in key == AVNumberOfChannelsKey || key == AVChannelLayoutKey || key == AVSampleRateKey }
        switch self {
        case .aac(let bitsPerSecond):
            let rates = Self.aacRates.lazy.map { range in min(max(format.sampleRate, range.mMinimum), range.mMaximum) }
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVSampleRateKey] = rates.min { first, second in abs(first - format.sampleRate) < abs(second - format.sampleRate) } ?? format.sampleRate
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
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: CMTimeScale(sampleRate.rounded())) }
        self.init(start: time(range.lowerBound), end: time(range.upperBound))
    }
}

extension AVAudioPCMBuffer {
    fileprivate func reverse() throws(RenderingError) {
        try (0..<Int(format.channelCount)).forEach { channel throws(RenderingError) in
            switch unsafe mutableChannelData(channel) {
            case .float(var samples):
                samples.withUnsafeMutableBufferPointer { buffer in
                    var values = buffer.extracting(first: Int(frameLength))
                    unsafe vDSP.reverse(&values)
                }
            default: throw .unmet(.parameters)
            }
        }
    }
}
