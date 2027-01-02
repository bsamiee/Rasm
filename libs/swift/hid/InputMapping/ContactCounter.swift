internal import Algorithms
public import CoreGraphics
public import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ContactCounts: Hashable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case finger
        case palm
    }

    public enum Region: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
        case total
        case upperHalf = "upper_half_area"
        case lowerHalf = "lower_half_area"
        case leftHalf = "left_half_area"
        case rightHalf = "right_half_area"
        case upperQuarter = "upper_quarter_area"
        case lowerQuarter = "lower_quarter_area"
        case leftQuarter = "left_quarter_area"
        case rightQuarter = "right_quarter_area"

        static let halves: [Self] = [.total, .upperHalf, .lowerHalf, .leftHalf, .rightHalf]
    }

    private static let names: [String: (kind: Kind, region: Region)] = {
        let measures = Region.allCases.map { (kind: Kind.finger, region: $0) } + Region.halves.map { (kind: Kind.palm, region: $0) }
        return Dictionary(uniqueKeysWithValues: measures.map { ("multitouch_extension_\($0.kind.rawValue)_count_\($0.region.rawValue)", $0) })
    }()

    public var fingers: [Region: Int] = [:]
    public var palms: [Region: Int] = [:]

    public subscript(kind: Kind, region: Region) -> Int {
        switch kind {
        case .finger: fingers[region] ?? 0
        case .palm: palms[region] ?? 0
        }
    }

    public var facts: [String: VariableValue] { Self.names.mapValues { .integer(Int64(self[$0.kind, $0.region])) } }

    subscript(name: String) -> VariableValue? { Self.names[name].map { .integer(Int64(self[$0.kind, $0.region])) } }
}

public struct ContactCounter: Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Options: Hashable, Sendable {
        public var topInset: Double = 0
        public var bottomInset: Double = 0
        public var leftInset: Double = 0
        public var rightInset: Double = 0
        public var palmSize: Double = 2
        @Init @Seconds public var touchDelay: Duration = .zero
        @Init @Seconds public var releaseDelay: Duration = .zero
        @Init @Seconds public var staleness: Duration = .seconds(3)

        fileprivate var area: CGRect { CGRect(x: leftInset, y: bottomInset, width: max(0, 1 - leftInset - rightInset), height: max(0, 1 - topInset - bottomInset)) }
    }

    @MemberwiseInit(.public) public struct Contact: Hashable, Sendable {
        public let id: Int32
        public let position: CGPoint
        public let size: Double
        public let isTouching: Bool
    }

    private struct Key: Hashable, Sendable {
        let device: UInt64
        let id: Int32
    }

    private struct Track: Sendable {
        var position: CGPoint
        var isTouching = false
        var changed: Duration
        var seen: Duration
        var isCounted = false
        var isInside = false
        var isPalm = false

        func due(_ options: Options) -> Duration {
            let settles = isCounted == isTouching ? nil : changed.deadline(after: isTouching ? options.touchDelay : options.releaseDelay)
            return min(settles ?? seen.deadline(after: options.staleness), seen.deadline(after: options.staleness))
        }

        func touching(_ isDown: Bool, at time: Duration) -> Self {
            var next = self
            (next.isTouching, next.changed) = isDown == isTouching ? (isTouching, changed) : (isDown, time)
            return next
        }

        func following(_ contact: Contact, at time: Duration, _ options: Options) -> Self {
            var next = touching(contact.isTouching, at: time)
            (next.position, next.seen) = (contact.position, time)
            (next.isInside, next.isPalm) = (isInside || options.area.contains(contact.position), isPalm || contact.size > options.palmSize)
            return next
        }

        func settled(at time: Duration, _ options: Options) -> Self? {
            var next = self
            next.isCounted = time - changed >= (isTouching ? options.touchDelay : options.releaseDelay) ? isTouching : isCounted
            return (next.isTouching || next.isCounted) && time - seen <= options.staleness ? next : nil
        }

        func regions(in area: CGRect) -> [ContactCounts.Region] {
            func share(_ value: CGFloat, _ start: CGFloat, _ length: CGFloat) -> CGFloat { length > 0 ? (value - start) / length : 0 }
            let (x, y) = (share(position.x, area.minX, area.width), share(position.y, area.minY, area.height))
            let sides: [(ContactCounts.Region, Bool)] = [
                (.total, true), (.leftHalf, x < 0.5), (.rightHalf, x >= 0.5), (.lowerHalf, y < 0.5), (.upperHalf, y >= 0.5), (.leftQuarter, x < 0.25), (.rightQuarter, x > 0.75),
                (.lowerQuarter, y < 0.25), (.upperQuarter, y > 0.75)
            ]
            return sides.filter(\.1).map(\.0)
        }
    }

    public var options: Options
    public private(set) var counts = ContactCounts()
    private var tracks: [Key: Track] = [:]

    public init(_ options: Options = .init()) { self.options = options }

    public var deadline: Duration? { tracks.values.lazy.map { $0.due(options) }.min() }

    // --- [INPUT]

    @discardableResult public mutating func receive(_ contacts: [Contact], from device: UInt64, at time: Duration) -> ContactCounts {
        let present = Set(contacts.map { Key(device: device, id: $0.id) })
        tracks = Dictionary(uniqueKeysWithValues: tracks.map { key, track in (key, key.device == device && !present.contains(key) ? track.touching(false, at: time) : track) })
        contacts.forEach { contact in
            let key = Key(device: device, id: contact.id)
            tracks[key] = (tracks[key] ?? Track(position: contact.position, changed: time, seen: time)).following(contact, at: time, options)
        }
        return advance(to: time)
    }

    @discardableResult public mutating func advance(to time: Duration) -> ContactCounts {
        tracks = tracks.compactMapValues { $0.settled(at: time, options) }
        return count()
    }

    @discardableResult public mutating func detach(_ device: UInt64? = nil) -> ContactCounts {
        tracks = tracks.filter { device != nil && $0.key.device != device }
        return count()
    }

    private mutating func count() -> ContactCounts {
        let area = options.area
        let counted = tracks.values.filter { $0.isInside && $0.isCounted }
        func histogram(_ tracks: [Track], in regions: [ContactCounts.Region]) -> [ContactCounts.Region: Int] {
            let touched: [ContactCounts.Region] = tracks.flatMap { track in track.regions(in: area) }.filter { regions.contains($0) }
            return Dictionary(touched.map { region in (region, 1) }, uniquingKeysWith: { total, one in total + one })
        }
        let (fingers, palms) = counted.partitioned(by: \.isPalm)
        counts = ContactCounts(fingers: histogram(fingers, in: ContactCounts.Region.allCases), palms: histogram(palms, in: ContactCounts.Region.halves))
        return counts
    }
}
