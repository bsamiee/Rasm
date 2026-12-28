internal import Algorithms
internal import Encoding
public import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
public import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ClipSpeed: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, Hashable, Sendable {
    private struct Key: Hashable, Sendable {
        let time: Double
        let speed: Double
    }

    private static let fastest = 1e6
    private static let longest = 1e9

    private let keys: [Key]

    public init(_ speed: Double) { keys = [Key(time: 0, speed: speed)] }

    public init(floatLiteral speed: Double) { self.init(speed) }

    public init(integerLiteral speed: Int) { self.init(Double(speed)) }

    public init(keys: [(after: Duration, speed: Double)]) {
        let stated = keys.map { key in Key(time: max(0, key.after / .seconds(1)), speed: key.speed) }.sorted { left, right in left.time < right.time }
        self.keys = stated.isEmpty ? [Key(time: 0, speed: 1)] : stated
    }

    var isPlayable: Bool { keys.allSatisfy { key in abs(key.speed) <= Self.fastest } }

    var isPlain: Bool { self == 1 }

    var runsBackward: Bool { keys.first { key in key.speed != 0 }.map { key in key.speed < 0 } ?? false }

    func at(_ seconds: Double) -> Double {
        switch (keys.last { key in key.time <= seconds }, keys.first { key in key.time > seconds }) {
        case (let left?, let right?): left.speed + (right.speed - left.speed) * (seconds - left.time) / (right.time - left.time)
        case (let key?, nil), (nil, let key?): key.speed
        case (nil, nil): 1
        }
    }

    func covered(in seconds: Double) -> Double {
        let (first, last) = (keys[0], keys[keys.count - 1])
        let ramps: Double = keys.adjacentPairs().reduce(0) { covered, pair -> Double in
            let (left, right) = pair
            let passed = min(max(seconds - left.time, 0), right.time - left.time)
            return covered + (passed > 0 ? passed * (left.speed + (right.speed - left.speed) * passed / (right.time - left.time) / 2) : 0)
        }
        return first.speed * min(seconds, first.time) + ramps + last.speed * max(seconds - last.time, 0)
    }

    func seconds(from place: Double, to end: Double) -> Double {
        let last = keys[keys.count - 1]
        let left = (last.speed < 0 ? 0 : end) - place - covered(in: last.time)
        return last.speed == 0 ? last.time : min(max(0, last.time + left / last.speed), Self.longest)
    }

    func knots(in range: Range<Double>) -> [Double] {
        let ramps = keys.adjacentPairs().flatMap { left, right -> [Double] in
            let steps = min(max(Int((abs(right.speed - left.speed) * 50).rounded(.up)), 1), 256)
            return (0..<steps).map { step in left.time + (right.time - left.time) * Double(step) / Double(steps) }
        }
        let inner = (ramps + [keys[keys.count - 1].time]).filter { time in time > range.lowerBound && time < range.upperBound }
        return [range.lowerBound] + inner + [range.upperBound]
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
    public var flow: Imaging_flow = .footage
    public var volume: Float = 1
    public var keepsPitch: Bool = true
}

public struct ClipEdit: ExpressibleByArrayLiteral, Hashable, Sendable {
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

    struct Source: Hashable, Sendable {
        let clip: ClipDecoder
        let look: ClipDecoder.Look
        let isBackward: Bool
        let pace: Double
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

// --- [DOCUMENTS] -----------------------------------------------------------------------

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
        switch keys.count {
        case 1: try stated.encode(keys[0].speed)
        case _: try stated.encode(keys.map { key in SIMD2(key.time, key.speed) })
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

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(cuts, forKey: .cuts)
        try stated.encode(ending, forKey: .ending)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Imaging_flow: @retroactive Hashable { public func hash(into hasher: inout Hasher) { withUnsafeBytes(of: self) { bytes in unsafe hasher.combine(bytes: bytes) } } }

// --- [CUTS]

extension ClipCut {
    var begin: Duration { start ?? (speed.runsBackward ? clip.length : .zero) }

    fileprivate var played: Duration { speed.isPlayable ? max(.zero, length ?? .seconds(speed.seconds(from: begin / .seconds(1), to: clip.length / .seconds(1)))) : .zero }

    fileprivate func source(of reading: ClipEdit.Reading, after time: Duration, eye: ImageFrame.Eye?, shares: Float) -> ClipEdit.Source? {
        let seconds = (time + ClipEdit.rounding) / .seconds(1)
        let (place, pace) = (begin + .seconds(speed.covered(in: seconds)), speed.at(seconds))
        let index = clip.index(of: min(max(place, .zero), clip.length))
        func apart(_ first: Int, _ second: Int) -> Double { (clip.times[second] - clip.times[first]) / .seconds(1) }
        func source(_ look: ClipDecoder.Look, pace scale: Double = 1) -> ClipEdit.Source { ClipEdit.Source(clip: clip, look: look, isBackward: pace < 0, pace: scale) }
        switch reading {
        case .motion:
            let before = index + (pace < 0 ? 1 : -1)
            return clip.times.indices.contains(before) ? source(.motion(from: before, to: index, flow: flow), pace: pace / apart(before, index)) : nil
        case .picture, .light:
            let form: ClipDecoder.Form = reading == .light ? .light : .working
            let passed: Double = (place - clip.times[index]) / .seconds(1)
            let share = between != .held && passed > 0 && index + 1 < clip.times.count ? (Float(min(passed / apart(index, index + 1), 1)) * shares).rounded() / shares : 0
            return switch between {
            case .mixed where share > 0: source(.mixed(index, share: share, form: form, eye: eye))
            case .moved where share > 0: source(.moved(index, share: share, flow: flow, form: form, eye: eye))
            case .held, .mixed, .moved: source(.frame(index, form: form, eye: eye))
            }
        }
    }

    fileprivate var changes: [Duration] {
        let (first, last) = (begin + ClipEdit.rounding, begin + played - ClipEdit.rounding)
        let steady = ImageTimeline.range(.zero..<played, framesPerSecond: clip.timeline.framesPerSecond)
        return speed.isPlain ? [.zero] + clip.times.filter { time in time > first && time < last }.map { time in time - begin } : (0..<steady.count).map(steady.time(of:))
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

    func source(of reading: Reading, at time: Duration, eye: ImageFrame.Eye? = nil, shares: Float = 65_536) throws(RenderingError) -> Source? {
        try requirePlayable()
        let (_, index, place) = place(at: time)
        return cuts[index].source(of: reading, after: place, eye: eye, shares: shares)
    }

    func entry(from time: Duration, toward ahead: Duration) -> Duration? {
        let (here, there) = (place(at: time), place(at: ahead))
        let (begin, span) = (ahead - there.time, spans[there.index].upperBound - spans[there.index].lowerBound)
        return here.turn == there.turn && here.index == there.index ? nil : ahead > time ? begin : begin + span - Self.edge
    }

    package func shot(_ reading: Reading, at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> Shot? {
        switch try source(of: reading, at: time, eye: eye) {
        case let source?: Shot(picture: try await source.clip.look(source.look, backward: source.isBackward), pace: source.pace)
        case nil: nil
        }
    }

    public func picture(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> ImageTexture {
        switch try await shot(.picture, at: time, eye: eye) {
        case let shot?: shot.picture
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func requirePlayable() throws(RenderingError) {
        switch (length > .zero, cuts.allSatisfy(\.speed.isPlayable)) {
        case (true, true): ()
        case (_, false): throw .refused(RenderingError.Refusal(.invalid, at: "speed", stating: "The speed of a cut is no number a clip plays at"))
        case (false, true): throw .refused(RenderingError.Refusal(.invalid, at: "cuts", stating: "The cuts show nothing. A cut that starts at the end of its clip, or whose speed ends at 0, states its length"))
        }
    }

    // --- [FACTS]

    public var starts: [Duration] { spans.map(\.lowerBound) }

    public var width: Int { cuts.first?.clip.width ?? 0 }

    public var height: Int { cuts.first?.clip.height ?? 0 }

    public var headroom: Float { cuts.map(\.clip.headroom).max() ?? 1 }

    public var encoding: ClipEncoding {
        let stated = cuts.map(\.clip.encoding)
        var encoding = stated.first ?? ClipEncoding()
        encoding.range = stated.map(\.range).max { left, right in left.breadth < right.breadth } ?? .sdr
        encoding.codec = encoding.codec.holding(encoding.range, alpha: encoding.alpha)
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
                ClipSound(cut.clip.url, start: cut.begin, speed: cut.speed, keepsPitch: cut.keepsPitch, volume: cut.volume, at: length * turn + span.lowerBound, length: span.upperBound - span.lowerBound)
            }
        }
    }

    var original: URL? {
        switch cuts.first {
        case let cut? where cuts.count == 1 && cut == ClipCut(cut.clip) && !cut.clip.isReduced: cut.clip.url
        default: nil
        }
    }
}

// --- [EXPORT]

extension ImagingQueue {
    public func export(
        _ edit: ClipEdit, to url: URL, as encoding: ClipEncoding? = nil, over timeline: ImageTimeline? = nil, width: Int? = nil, height: Int? = nil, sounds: [ClipSound] = [],
        within memory: PixelBudget = .memory, pace: scheduling_pace = scheduling_pace_shared, progress: (@Sendable (Double) async -> Void)? = nil,
        draw: ((ImageFrame) async throws(RenderingError) -> GPUSubmission?)? = nil
    ) async throws(RenderingError) {
        let asked = timeline ?? edit.timeline()
        var written = encoding ?? edit.encoding
        written.range = written.range == .preserve ? edit.encoding.range : written.range
        switch edit.original {
        case let original? where encoding == nil && timeline == nil && width == nil && height == nil && sounds.isEmpty && draw == nil && original.pathExtension.lowercased() == url.pathExtension.lowercased():
            try await writeFile(at: url) { file throws(RenderingError) in
                try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.copyItem(at: original, to: file) }
            }
        default:
            try await export(
                to: url, as: written, over: asked, width: width ?? edit.width, height: height ?? edit.height, sounds: edit.sounds(over: asked) + sounds, headroom: edit.headroom, within: memory, pace: pace,
                progress: progress
            ) { frame async throws(RenderingError) in
                switch draw {
                case let draw?: try await draw(frame)
                case nil: try await frame.draw(edit.picture(at: frame.time, eye: frame.eye))
                }
            }
        }
    }
}
