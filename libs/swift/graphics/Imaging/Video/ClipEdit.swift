internal import Algorithms
public import Containers
internal import Encoding
public import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
public import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ClipSpeed: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, Hashable, Sendable {
    private struct Leg: Hashable, Sendable {
        let start: Double
        let place: Double
        let speed: Double
        var gain = 0.0

        func pace(at seconds: Double) -> Double { speed + gain * (seconds - start) }

        func covered(in seconds: Double) -> Double { place + (seconds - start) * (speed + pace(at: seconds)) / 2 }
    }

    private static let fastest = 1e6
    private static let longest = 1e9

    private let legs: [Leg]

    public init(_ speed: Double) { self.init(keys: [(.zero, speed)]) }

    public init(floatLiteral speed: Double) { self.init(speed) }

    public init(integerLiteral speed: Int) { self.init(Double(speed)) }

    public init(keys: [(after: Duration, speed: Double)]) {
        let named: [(after: Duration, speed: Double)] = keys.isEmpty ? [(.zero, 1)] : keys
        let stated = named.map { key in (time: max(0, key.after / .seconds(1)), speed: key.speed) }.sorted { left, right in left.time < right.time }
        legs = zip(stated, stated.dropFirst() + stated.suffix(1)).reductions(Leg(start: 0, place: 0, speed: stated[0].speed)) { leg, pair -> Leg in
            let (key, next) = pair
            let passed: Double = next.time - key.time
            return Leg(start: key.time, place: leg.covered(in: key.time), speed: key.speed, gain: passed > 0 ? (next.speed - key.speed) / passed : 0)
        }
    }

    var isPlayable: Bool { legs.allSatisfy { leg in abs(leg.speed) <= Self.fastest } }

    var runsBackward: Bool {
        let moving = legs.first { leg in leg.speed != 0 }
        return moving.map { leg in leg.speed < 0 } ?? false
    }

    private func leg(at seconds: Double) -> Leg { legs[max(0, legs.partitioningIndex { leg in leg.start > seconds } - 1)] }

    func at(_ seconds: Double) -> Double { leg(at: seconds).pace(at: seconds) }

    func covered(in seconds: Double) -> Double { leg(at: seconds).covered(in: seconds) }

    func seconds(from place: Double, to end: Double) -> Double {
        let last = legs[legs.count - 1]
        let left = (last.speed < 0 ? 0 : end) - place - last.place
        return last.speed == 0 ? last.start : min(max(0, last.start + left / last.speed), Self.longest)
    }

    func knots(in range: Range<Double>, sampleRate: Double) -> [Double] {
        let inner = legs.adjacentPairs().flatMap { leg, next -> [Double] in
            let (first, last) = (max(range.lowerBound, leg.start), min(range.upperBound, next.start))
            let reversal = leg.gain == 0 ? first : leg.start - leg.speed / leg.gain
            let ends = first < reversal && reversal < last ? [first, reversal, last] : [first, last]
            return ends.adjacentPairs().flatMap { lower, upper -> [Double] in
                let span = max(upper - lower, 0)
                let midpointError = abs(leg.gain) * span * span / 8
                let steps = max(Int(exactly: (2 * sampleRate * midpointError).squareRoot().rounded(.up)) ?? 1, 1)
                return span == 0 ? [] : (1...steps).map { step in step == steps ? upper : lower + span * Double(step) / Double(steps) }
            }
        }
        return [range.lowerBound] + inner.prefix { $0 < range.upperBound } + [range.upperBound]
    }
}

@MemberwiseInit(.public) public struct ClipCut: Editable, Hashable, Sendable {
    public enum Between: String, Codable, Hashable, Sendable {
        case held
        case mixed
        case moved
    }

    @Init(label: "_") public var clip: ClipDecoder
    public var start: Duration? = nil
    public var length: Duration? = nil
    public var speed: ClipSpeed = 1
    public var between: Between = .held
    public var flow: imaging_flow = .footage
    public var volume: Float = 1
    public var keepsPitch: Bool = true
}

public struct ClipEdit: ExpressibleByArrayLiteral, Hashable, PictureSequence {
    public enum Ending: String, Codable, Hashable, Sendable {
        case hold
        case loop
    }

    package enum Reading: Hashable, Sendable {
        case picture
        case light
        case motion
    }

    package struct Shot: Sendable {
        package let picture: ImageTexture
        package let pace: Double
    }

    package struct Source: Hashable, Sendable {
        let clip: ClipDecoder
        let look: ClipDecoder.Look
        let isBackward: Bool
        let pace: Double

        var made: Shot? { clip.made(look).map { picture in Shot(picture: picture, pace: pace) } }

        package func shot() async throws(RenderingError) -> Shot { Shot(picture: try await clip.look(look, backward: isBackward), pace: pace) }
    }

    static let rounding: Duration = .microseconds(1)
    private static let edge: Duration = .microseconds(2)

    public let cuts: [ClipCut]
    public let ending: Ending
    public let length: Duration
    private let spans: [Range<Duration>]

    public init(_ cuts: [ClipCut], ending: Ending = .loop) {
        spans = Array(cuts.reductions(Duration.zero..<Duration.zero) { span, cut in span.upperBound..<span.upperBound + cut.played }.dropFirst())
        (self.cuts, self.ending, length) = (cuts, ending, spans.last?.upperBound ?? .zero)
    }

    public init(arrayLiteral cuts: ClipCut...) { self.init(cuts) }

    public init(_ clip: ClipDecoder, ending: Ending = .loop) { self.init([ClipCut(clip)], ending: ending) }
}

// --- [DOCUMENTS]

extension ClipSpeed: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.singleValueContainer()
        switch try stated.decodeIfMatching([SIMD2<Double>].self) {
        case let keys?: self.init(keys: keys.map { key in (after: .seconds(key.x), speed: key.y) })
        case nil: self.init(try stated.decode(Double.self))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.singleValueContainer()
        let keys = legs.dropFirst().map { leg in SIMD2(leg.start, leg.speed) }
        switch keys.count {
        case 1: try stated.encode(keys[0].y)
        case _: try stated.encode(keys)
        }
    }
}

extension ClipCut: Codable {
    private enum CodingKeys: CodingKey { case clip, start, length, speed, between, flow, volume, keepsPitch }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try DesignParts.of(decoder.userInfo).opened(stated.decode(forKey: .clip), as: ClipDecoder.self))
        start = try stated.decode(Seconds<Duration?>.self, forKey: .start).wrappedValue
        length = try stated.decode(Seconds<Duration?>.self, forKey: .length).wrappedValue
        speed = try stated.decode(forKey: .speed, default: speed)
        between = try stated.decode(forKey: .between, default: between)
        flow = try stated.decode(forKey: .flow, default: flow)
        volume = try stated.decode(forKey: .volume, default: volume)
        keepsPitch = try stated.decode(forKey: .keepsPitch, default: keepsPitch)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(DesignParts.of(encoder.userInfo).path(of: clip.url), forKey: .clip)
        try stated.encodeIfPresent(start.map { start in Seconds(wrappedValue: start) }, forKey: .start)
        try stated.encodeIfPresent(length.map { length in Seconds(wrappedValue: length) }, forKey: .length)
        try stated.encode(speed, forKey: .speed)
        try stated.encode(between, forKey: .between)
        try stated.encode(flow, forKey: .flow)
        try stated.encode(volume, forKey: .volume)
        try stated.encode(keepsPitch, forKey: .keepsPitch)
    }
}

extension ClipEdit: Codable {
    private enum CodingKeys: CodingKey { case cuts, ending }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try stated.decode(forKey: .cuts), ending: try stated.decode(forKey: .ending, default: .loop))
    }
}

// --- [CUTS]

extension ClipCut {
    var begin: Duration { start ?? (speed.runsBackward ? clip.length : .zero) }

    fileprivate var played: Duration {
        let reached: Double = speed.seconds(from: begin / .seconds(1), to: clip.length / .seconds(1))
        let shown: Duration = length ?? .seconds(reached)
        return speed.isPlayable ? max(.zero, shown) : .zero
    }

    fileprivate func source(of reading: ClipEdit.Reading, after time: Duration, eye: ImageFrame.Eye?, shares: Float) -> ClipEdit.Source? {
        let (seconds, timeline) = ((time + ClipEdit.rounding) / .seconds(1), clip.timeline)
        let (place, pace) = (begin + .seconds(speed.covered(in: seconds)), speed.at(seconds))
        let index = timeline.index(at: min(max(place, .zero), clip.length))
        let isMotion = reading == .motion
        let other = isMotion && pace >= 0 ? index - 1 : index + 1
        let isPaired = other >= 0 && other < timeline.count
        let apart: Double = isPaired ? (timeline.time(of: index) - timeline.time(of: other)) / .seconds(1) : 1
        let passed: Double = (timeline.time(of: index) - place) / .seconds(1)
        let part: Double = isPaired && between != .held ? min(passed / apart, 1) : 0
        let share = (Float(part) * shares).rounded() / shares
        let step: ClipDecoder.Step = isMotion ? .flowing(from: other, flow) : share > 0 ? .between(share, between == .moved ? flow : nil) : .still
        let look = ClipDecoder.Look(index: index, reading: reading, eye: eye, step: step)
        let source = ClipEdit.Source(clip: clip, look: look, isBackward: pace < 0, pace: isMotion ? pace / apart : 1)
        return isMotion && !isPaired ? nil : source
    }

    fileprivate var changes: [Duration] {
        let (first, last) = (begin + ClipEdit.rounding, begin + played - ClipEdit.rounding)
        let own = clip.timeline.times.filter { time in time > first && time < last }.map { time in time - begin }
        return speed == 1 ? [.zero] + own : ImageTimeline.range(.zero..<played, framesPerSecond: clip.timeline.framesPerSecond).times
    }
}

// --- [FRAMES]

extension ClipEdit {
    private func place(at time: Duration) -> (turn: Int, index: Int, time: Duration) {
        let turn = ending == .loop ? ((time + Self.rounding) / length).rounded(.down) : 0
        let place = ending == .loop ? time - length * turn : min(max(time, .zero), length - Self.edge)
        let index = max(0, spans.partitioningIndex { span in span.lowerBound > place + Self.rounding } - 1)
        return (Int(turn), index, max(.zero, place - spans[index].lowerBound))
    }

    package func source(of reading: Reading, at time: Duration, eye: ImageFrame.Eye? = nil, shares: Float = 65_536) throws(RenderingError) -> Source? {
        try requirePlayable()
        let (_, index, place) = place(at: time)
        return cuts[index].source(of: reading, after: place, eye: eye, shares: shares)
    }

    func entry(from time: Duration, toward ahead: Duration) -> Duration? {
        let (here, there) = (place(at: time), place(at: ahead))
        let (begin, span) = (ahead - there.time, spans[there.index].upperBound - spans[there.index].lowerBound)
        return here.turn == there.turn && here.index == there.index ? nil : ahead > time ? begin : begin + span - Self.edge
    }

    public func picture(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> ImageTexture {
        switch try await source(of: .picture, at: time, eye: eye)?.shot() {
        case let shot?: shot.picture
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func requirePlayable() throws(RenderingError) {
        try RenderingError.require(cuts.allSatisfy(\.speed.isPlayable), .invalid, at: "speed", stating: "The speed of a cut is no number a clip plays at")
        try RenderingError.require(length > .zero, .invalid, at: "cuts", stating: "The cuts show nothing. A cut that starts at the end of its clip, or whose speed ends at 0, states its length")
    }

    // --- [FACTS]

    public var starts: [Duration] { spans.map(\.lowerBound) }

    public var width: Int { cuts.first?.clip.width ?? 0 }

    public var height: Int { cuts.first?.clip.height ?? 0 }

    public var headroom: Float { cuts.map(\.clip.headroom).max() ?? 1 }

    public var encoding: ClipEncoding {
        var encoding = cuts.first?.clip.encoding ?? ClipEncoding()
        let (held, widest) = (cuts.map(\.clip.encoding.range), [ClipEncoding.Range.hdr10(), .hlg(), .displayP3, .sdr])
        encoding.range = widest.first { range in held.contains(range) }
        let isHeld = encoding.range?.ceiling == nil || encoding.codec.isDeep
        encoding.codec = isHeld ? encoding.codec : encoding.alpha == .opaque ? .hevc10 : .proRes4444
        return encoding
    }

    public func timeline(framesPerSecond: Double? = nil) -> ImageTimeline {
        switch framesPerSecond {
        case let rate?: .range(.zero..<length, framesPerSecond: rate)
        case nil: .frames(at: zip(cuts, spans).flatMap { cut, span in cut.changes.map { time in span.lowerBound + time } }, until: length)
        }
    }

    public func sounds(over timeline: ImageTimeline) -> [ClipSound] {
        let turns = [timeline.drawn.lowerBound, timeline.drawn.upperBound].map { time in length > .zero ? Int((time / length).rounded(.down)) : 0 }
        return (ending == .loop ? turns[0]...turns[1] : 0...0).flatMap { turn in
            zip(cuts, spans).map { cut, span in
                ClipSound(
                    cut.clip.url, start: cut.begin, speed: cut.speed, keepsPitch: cut.keepsPitch, volume: cut.volume, at: length * turn + span.lowerBound, length: span.upperBound - span.lowerBound)
            }
        }
    }

    fileprivate var whole: ClipDecoder? {
        cuts.first.flatMap { cut in
            let isWhole = cuts == [ClipCut(cut.clip)] && !cut.clip.isReduced
            return isWhole ? cut.clip : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_flow: @retroactive Hashable { public func hash(into hasher: inout Hasher) { withUnsafeBytes(of: self) { bytes in unsafe hasher.combine(bytes: bytes) } } }

// --- [EXPORT]

extension ImagingQueue {
    public func export(
        _ edit: ClipEdit, to url: URL, as encoding: ClipEncoding? = nil, over timeline: ImageTimeline? = nil, width: Int? = nil, height: Int? = nil, sounds: [ClipSound] = [],
        within memory: PixelBudget = .memory, pace: scheduling_pace = scheduling_pace.shared, progress: (@Sendable (Double) async -> Void)? = nil,
        draw: ((ImageFrame) async throws(RenderingError) -> GPUSubmission?)? = nil
    ) async throws(RenderingError) {
        let isUntouched = encoding == nil && timeline == nil && width == nil && height == nil
        let isBare = sounds.isEmpty && draw == nil
        switch edit.whole {
        case let clip? where isUntouched && isBare && clip.url.pathExtension.lowercased() == url.pathExtension.lowercased():
            try await writeFile(at: url) { file throws(RenderingError) in try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.copyItem(at: clip.url, to: file) } }
        default:
            let asked = timeline ?? edit.timeline()
            var written = encoding ?? edit.encoding
            written.range = written.range ?? edit.encoding.range
            try await export(
                to: url, as: written, over: asked, width: width ?? edit.width, height: height ?? edit.height, sounds: edit.sounds(over: asked) + sounds, headroom: edit.headroom, within: memory,
                pace: pace, progress: progress
            ) { frame async throws(RenderingError) in
                switch draw {
                case let draw?: try await draw(frame)
                case nil: try await frame.draw(edit.picture(at: frame.time, eye: frame.eye))
                }
            }
        }
    }
}
