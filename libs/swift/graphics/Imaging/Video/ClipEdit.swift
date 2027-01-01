internal import Algorithms
public import Containers
internal import Encoding
public import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
public import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ClipEdit: ExpressibleByArrayLiteral, Hashable, PictureSequence {
    public enum Ending: String, Codable, Hashable, Sendable {
        case hold
        case loop
    }

    @MemberwiseInit(.public) public struct Channel: Hashable, Sendable {
        public enum Reading: Hashable, Sendable {
            case picture
            case light
            case motion
        }

        @Init(label: "_") public let reading: Reading
        public var eye: ImageFrame.Eye? = nil
    }

    public struct Shot: Sendable {
        public let picture: ImageTexture
        public let pace: Double
    }

    public struct Source: Hashable, Sendable {
        public let clip: ClipDecoder
        let look: ClipDecoder.Look
        public let isBackward: Bool
        public let pace: Double

        public var index: Int { look.index }
        public var channel: Channel { look.channel }
        public var made: Shot? { clip.made(look).map { picture in Shot(picture: picture, pace: pace) } }

        func shows(_ other: Self) -> Bool { clip === other.clip && look == other.look }

        public func shot() async throws(RenderingError) -> Shot { Shot(picture: try await clip.look(look, backward: isBackward), pace: pace) }
    }

    private struct Place {
        let turn: Int128
        let cut: Int
        let offset: Duration
        let isEnd: Bool
    }

    public let cuts: [ClipCut]
    public let ending: Ending
    public let length: Duration
    private let spans: [Range<Duration>]
    private let hasValidSpeeds: Bool

    public init(_ cuts: [ClipCut], ending: Ending = .loop) {
        hasValidSpeeds = cuts.allSatisfy(\.speed.isPlayable)
        spans = Array(cuts.reductions(Duration.zero..<Duration.zero) { span, cut in span.upperBound..<span.upperBound + cut.played }.dropFirst())
        (self.cuts, self.ending, length) = (cuts, ending, spans.last?.upperBound ?? .zero)
    }

    public init(arrayLiteral cuts: ClipCut...) { self.init(cuts) }
    public init(_ clip: ClipDecoder, ending: Ending = .loop) { self.init([ClipCut(clip)], ending: ending) }
}

extension ClipEdit {
    public var starts: [Duration] { spans.map(\.lowerBound) }
    public var width: Int { cuts.first?.clip.width ?? 0 }
    public var height: Int { cuts.first?.clip.height ?? 0 }
    public var headroom: Float { cuts.lazy.map(\.clip.headroom).max() ?? 1 }

    public var encoding: ClipEncoding {
        var encoding = cuts.first?.clip.encoding ?? ClipEncoding()
        let held = cuts.compactMap(\.clip.encoding.range)
        encoding.range = ClipEncoding.Range.widest.firstNonNil { range in held.first(where: range.isAlike) }
        let isHeld = encoding.range?.ceiling == nil || encoding.codec.isDeep
        encoding.codec = isHeld ? encoding.codec : encoding.alpha == .opaque ? .hevc10 : .proRes4444
        return encoding
    }

    fileprivate var whole: ClipDecoder? {
        cuts.first.flatMap { cut in
            let isWhole = cuts == [ClipCut(cut.clip)] && !cut.clip.isReduced
            return isWhole ? cut.clip : nil
        }
    }

    public func picture(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> ImageTexture {
        switch try await source(on: .init(.picture, eye: eye), at: time)?.shot() {
        case let shot?: shot.picture
        case nil: throw .unmet(.requiredInput)
        }
    }

    public func timeline(framesPerSecond: Double? = nil) -> ImageTimeline {
        switch framesPerSecond {
        case let rate?: .range(.zero..<length, framesPerSecond: rate)
        case nil: .frames(at: zip(cuts, spans).flatMap { cut, span in cut.changes(in: span) }, until: length)
        }
    }

    public func sounds(over timeline: ImageTimeline) -> [ClipSound] {
        let turns: Range<Int128>
        switch ending {
        case _ where timeline.count == 0 || length == .zero: turns = 0..<0
        case .hold: turns = 0..<1
        case .loop:
            let drawn = timeline.drawn
            let end = loop(at: drawn.upperBound)
            turns = loop(at: drawn.lowerBound).turn..<(end.offset == .zero ? end.turn : end.turn + 1)
        }
        return turns.flatMap { turn in
            let offset = Duration(attoseconds: length.attoseconds * turn)
            return zip(cuts, spans).map { cut, span in
                ClipSound(cut.clip.url, start: cut.begin, speed: cut.speed, keepsPitch: cut.keepsPitch, volume: cut.volume, at: offset + span.lowerBound, length: span.upperBound - span.lowerBound)
            }
        }
    }

    public func source(on channel: Channel, at time: Duration, shares: Float? = nil) throws(RenderingError) -> Source? {
        let place = try place(at: time)
        return cuts[place.cut].source(on: channel, after: place.offset, isEnd: place.isEnd, shares: shares)
    }

    func entry(on channel: Channel, from time: Duration, toward ahead: Duration, shares: Float) throws(RenderingError) -> Source? {
        let (here, there) = try (place(at: time), place(at: ahead))
        let isBackward = ahead < time
        let offset = isBackward ? spans[there.cut].upperBound - spans[there.cut].lowerBound : .zero
        return here.turn == there.turn && here.cut == there.cut ? nil : cuts[there.cut].source(on: channel, after: offset, isEnd: isBackward, shares: shares)
    }

    private func loop(at time: Duration) -> (turn: Int128, offset: Duration) {
        let (turns, rest) = time.attoseconds.quotientAndRemainder(dividingBy: length.attoseconds)
        return rest < 0 ? (turns - 1, Duration(attoseconds: rest + length.attoseconds)) : (turns, Duration(attoseconds: rest))
    }

    private func place(at time: Duration) throws(RenderingError) -> Place {
        try RenderingError.require(hasValidSpeeds, .invalid, at: "speed", stating: "The speed of a cut is no number a clip plays at")
        try RenderingError.require(length > .zero, .invalid, at: "cuts", stating: "The cuts show nothing. A cut that starts at the end of its clip, or whose speed ends at 0, states its length")
        let (turn, shown) = ending == .loop ? loop(at: time) : (0, max(time, .zero))
        let found = spans.partitioningIndex { span in span.upperBound > shown }
        let isEnd = found == spans.count
        let cut = isEnd ? spans.lastIndex { span in !span.isEmpty } ?? 0 : found
        return Place(turn: turn, cut: cut, offset: min(shown, length) - spans[cut].lowerBound, isEnd: isEnd)
    }
}

extension ClipEdit: Codable {
    private enum CodingKeys: CodingKey { case cuts, ending }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try stated.decode(forKey: .cuts), ending: try stated.decode(forKey: .ending, default: .loop))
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

extension ClipCut {
    var begin: Duration { start ?? (speed.runsBackward ? clip.length : .zero) }

    fileprivate var played: Duration {
        switch length {
        case _ where !speed.isPlayable: .zero
        case let length?: max(.zero, length)
        case nil: max(.zero, speed.unit.map { unit in unit > 0 ? clip.length - begin : begin } ?? .seconds(speed.seconds(from: begin / .seconds(1), to: clip.length / .seconds(1))))
        }
    }

    fileprivate func changes(in span: Range<Duration>) -> [Duration] {
        let (timeline, played) = (clip.timeline, span.upperBound - span.lowerBound)
        switch speed.unit {
        case let unit? where played > .zero:
            let (first, last) = unit > 0 ? (begin, begin + played) : (begin - played, begin)
            let lower = timeline.boundary(at: first, including: false)
            let upper = timeline.boundary(at: last, including: true)
            return (0...(upper - lower)).map { offset in
                let index = unit > 0 ? lower + offset - 1 : upper - offset
                return offset == 0 ? span.lowerBound : span.lowerBound + (timeline.time(of: index) - begin) * unit
            }
        default: return ImageTimeline.range(span, framesPerSecond: timeline.framesPerSecond).times
        }
    }

    fileprivate func source(on channel: ClipEdit.Channel, after time: Duration, isEnd: Bool, shares: Float?) -> ClipEdit.Source? {
        let (seconds, timeline) = (time / .seconds(1), clip.timeline)
        let (place, pace) = speed.unit.map { unit in (begin + time * unit, Double(unit)) } ?? speed.position(after: seconds, from: begin)
        var held: Int { timeline.index(at: place, strictly: isEnd ? pace > 0 : pace < 0) }
        func source(_ index: Int, _ step: ClipDecoder.Step = .still, pace own: Double = 1) -> ClipEdit.Source {
            ClipEdit.Source(clip: clip, look: .init(index: index, channel: channel, step: step), isBackward: pace < 0, pace: own)
        }
        switch (channel.reading, between) {
        case (.motion, _):
            let shown = held
            let other = pace > 0 ? shown - 1 : shown + 1
            let reach = speed.reach(in: seconds)
            let isShown =
                pace > 0
                ? other >= 0 && begin + .seconds(reach.lowerBound) < timeline.time(of: shown) : pace < 0 && other < timeline.count && begin + .seconds(reach.upperBound) > timeline.time(of: other)
            return isShown ? source(shown, .flowing(from: other, flow), pace: pace / ((timeline.time(of: shown) - timeline.time(of: other)) / .seconds(1))) : nil
        case (_, .held): return source(held)
        case (_, .mixed), (_, .moved):
            let lower = timeline.index(at: place)
            let apart = lower + 1 < timeline.count ? (timeline.time(of: lower + 1) - timeline.time(of: lower)) / .seconds(1) : .infinity
            let exact = Float(min(max((place - timeline.time(of: lower)) / .seconds(1) / apart, 0), 1))
            let share = shares.map { shares in shares.isFinite && shares >= 1 ? (exact * shares).rounded() / shares : exact } ?? exact
            return share <= 0 ? source(lower) : share >= 1 ? source(lower + 1) : source(lower, .between(share, between == .moved ? flow : nil))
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
    let isPlayable: Bool
    let unit: Int?
    let runsBackward: Bool

    public init(_ speed: Double) { self.init(keys: [(.zero, speed)]) }
    public init(floatLiteral speed: Double) { self.init(speed) }
    public init(integerLiteral speed: Int) { self.init(Double(speed)) }

    public init(keys: [(after: Duration, speed: Double)]) {
        let named: [(after: Duration, speed: Double)] = keys.isEmpty ? [(.zero, 1)] : keys
        let stated = named.map { key in (time: max(0, key.after / .seconds(1)), speed: key.speed) }.sorted { left, right in left.time < right.time }
        let legs = zip(stated, stated.dropFirst() + stated.suffix(1)).reductions(Leg(start: 0, place: 0, speed: stated[0].speed)) { leg, pair -> Leg in
            let (key, next) = pair
            let passed: Double = next.time - key.time
            return Leg(start: key.time, place: leg.covered(in: key.time), speed: key.speed, gain: passed > 0 ? (next.speed - key.speed) / passed : 0)
        }
        self.legs = legs
        isPlayable = legs.allSatisfy { leg in abs(leg.speed) <= Self.fastest && leg.start <= Self.longest && leg.place.isFinite }
        unit = [1, -1].first { unit in legs.allSatisfy { leg in leg.speed == Double(unit) } }
        runsBackward = legs.first { leg in leg.speed != 0 }.map { leg in leg.speed < 0 } ?? false
    }

    func covered(in seconds: Double) -> Double { leg(at: seconds).covered(in: seconds) }

    fileprivate func position(after seconds: Double, from start: Duration) -> (Duration, Double) {
        let leg = leg(at: seconds)
        return (start + .seconds(leg.covered(in: seconds)), leg.pace(at: seconds))
    }

    fileprivate func reach(in seconds: Double) -> ClosedRange<Double> {
        let elapsed = max(seconds, 0)
        let ends = legs.count > 2 ? pieces(in: 0..<elapsed).lazy.map { leg, span in leg.covered(in: span.upperBound) }.minAndMax() : nil
        switch ends {
        case (let low, let high)?: return min(0, low)...max(0, high)
        case nil:
            let end = covered(in: elapsed)
            return min(0, end)...max(0, end)
        }
    }

    func seconds(from place: Double, to end: Double) -> Double {
        let left = pieces(in: 0..<Double.infinity).lazy.compactMap { leg, span -> Double? in
            let (speed, direction) = (leg.pace(at: span.lowerBound), span.upperBound.isFinite ? leg.pace(at: (span.lowerBound + span.upperBound) / 2) : leg.speed)
            let distance = (direction < 0 ? 0 : end) - place - leg.covered(in: span.lowerBound)
            let root = (speed * speed + 2 * leg.gain * distance).squareRoot()
            let time = span.lowerBound + (distance * direction > 0 ? 2 * distance / (speed + (direction < 0 ? -root : root)) : 0)
            return direction != 0 && time <= span.upperBound ? time : nil
        }.first
        return min(left ?? legs[legs.count - 1].start, Self.longest)
    }

    func knots(in range: Range<Double>, sampleRate: Double) -> [Double] {
        let inner = pieces(in: range).flatMap { leg, span -> [Double] in
            let length = span.upperBound - span.lowerBound
            let steps = min(max(Int(exactly: (sampleRate * abs(leg.gain) * length * length / 4).squareRoot().rounded(.up)) ?? 1, 1), 1 << 16)
            return (1...steps).map { step in step == steps ? span.upperBound : span.lowerBound + length * Double(step) / Double(steps) }
        }
        return [range.lowerBound] + inner.prefix { knot in knot < range.upperBound } + [range.upperBound]
    }

    private func leg(at seconds: Double) -> Leg { legs[max(0, legs.partitioningIndex { leg in leg.start > seconds } - 1)] }

    private func pieces(in range: Range<Double>) -> [(leg: Leg, span: Range<Double>)] {
        zip(legs, legs.dropFirst().map(\.start) + [.infinity]).flatMap { leg, end -> [(leg: Leg, span: Range<Double>)] in
            let (first, last) = (max(range.lowerBound, leg.start), min(range.upperBound, end))
            let turn = leg.gain == 0 ? first : leg.start - leg.speed / leg.gain
            let ends = first < turn && turn < last ? [first, turn, last] : [first, last]
            return first < last ? ends.adjacentPairs().map { lower, upper in (leg, lower..<upper) } : []
        }
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_flow: @retroactive Hashable {}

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
            try await writeFile(at: url) { file async throws(RenderingError) in try await copyFile(from: clip.url, to: file) }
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
