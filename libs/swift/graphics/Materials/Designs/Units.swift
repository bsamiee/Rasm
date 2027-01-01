internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import MaterialsLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialName: Hashable, Sendable, ExpressibleByStringLiteral {
    public let number: UInt32
    public let text: String?

    public init(_ text: String) { (number, self.text) = (unsafe material_word_number(text, text.utf8.count), text) }
    public init(stringLiteral text: String) { self.init(text) }

    @unsafe fileprivate init?(_ number: UInt32, _ text: UnsafePointer<CChar>?) {
        switch number {
        case 0: return nil
        default: (self.number, self.text) = (number, unsafe text.map { text in unsafe String(cString: text) })
        }
    }
}

@MemberwiseInit(.public) public struct MaterialWall: Sendable {
    @MemberwiseInit(.public) public struct Zone: Sendable {
        public var name: MaterialName? = nil
        public var curve: [material_curve_corner] = []
        public var rings: [material_ring] = []
        public var limits: [material_zone_limit] = []
        public var lots: [material_lot] = []
        public var vault: Float = 0
        public var aimAlong: Float = 0
        public var place: SIMD2<Float> = .zero
        public var span: Float
        public var turn: Float = 0
        public var jamb: Float = 0
        public var isClosed: Bool = false
        public var isPanel: Bool = false
        public var haunch: Float = 0
        public var farCenter: Float = 0
        public var aim: Float = 0
        public var step: SIMD2<Float> = .zero
        public var columns: Int = 1
        public var rows: Int = 1
    }

    public var lines: [material_wall_line] = []
    public var face: Float = 0
    public var low: SIMD3<Float> = .zero
    public var high: SIMD3<Float> = .zero
    public var object: UInt32 = 0
    public var outline: [material_set_corner] = []
    public var zones: [Zone] = []
    public var choices: [material_unit_choice] = []
    public var left: material_wall_end = .init()
    public var right: material_wall_end = .init()
    public var fewestPieces: Int = 0
}

extension MaterialWall: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        let rows = one.outline.elementsEqual(other.outline, by: identical) && one.choices.elementsEqual(other.choices, by: identical) && one.zones == other.zones
        let ends = identical(one.left, other.left) && identical(one.right, other.right)
        let box = (one.face, one.low, one.high) == (other.face, other.low, other.high)
        return rows && ends && box && one.lines.elementsEqual(other.lines, by: identical) && (one.object, one.fewestPieces) == (other.object, other.fewestPieces)
    }

    @unsafe func record(in arena: RecordArena) throws(RenderingError) -> material_unit_object {
        let zones = try unsafe zones.map { zone throws(RenderingError) in try unsafe zone.record(in: arena) }
        return try unsafe material_unit_object(
            lines: arena.rows(lines, at: "lines", as: material_wall_line_rows.init), face: face, low: packed_float3(low), high: packed_float3(high), object: object,
            choices: arena.rows(choices, at: "choices", as: material_unit_choice_rows.init), edges: arena.rows(outline, at: "outline", as: material_set_corner_rows.init),
            zones: arena.rows(zones, at: "zones", as: material_zone_rows.init), left: left, right: right, shared: UInt32(whole: fewestPieces, at: "fewestPieces"), reserved: 0)
    }
}

extension MaterialWall.Zone: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        let rows = one.curve.elementsEqual(other.curve, by: identical) && one.rings.elementsEqual(other.rings, by: identical) && one.limits.elementsEqual(other.limits, by: identical)
        let place = (one.name, one.place, one.step, one.columns, one.rows) == (other.name, other.place, other.step, other.columns, other.rows)
        let form = (one.span, one.turn, one.jamb, one.haunch, one.farCenter, one.aim) == (other.span, other.turn, other.jamb, other.haunch, other.farCenter, other.aim)
        let otherRows = one.lots.elementsEqual(other.lots, by: identical)
        return rows && otherRows && place && form && (one.isClosed, one.isPanel, one.vault, one.aimAlong) == (other.isClosed, other.isPanel, other.vault, other.aimAlong)
    }

    @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> material_zone {
        try unsafe material_zone(
            name: name?.number ?? 0, vault: vault, lots: arena.rows(lots, at: "lots", as: material_lot_rows.init), curve: arena.rows(curve, at: "curve", as: material_curve_corner_rows.init),
            rings: arena.rows(rings, at: "rings", as: material_ring_rows.init), limits: arena.rows(limits, at: "limits", as: material_zone_limit_rows.init), place: .init(x: place.x, y: place.y),
            step: .init(x: step.x, y: step.y), columns: UInt32(whole: columns, at: "columns"), rows: UInt32(whole: rows, at: "rows"), span: span, turn: turn, jamb: jamb, closed: isClosed ? 1 : 0,
            panel: isPanel ? 1 : 0, haunch: haunch, far_center: farCenter, aim_along: aimAlong, aim: aim)
    }
}

public struct MaterialUnits: Sendable {
    @MemberwiseInit(.public) public struct Request: Sendable {
        public var regions: [material_unit_region] = []
        public var step: Int? = nil
        public var tile: material_tile = .init(width: 0, height: 0, stretch: 1)
        public var state: material_unit_state = .set_out
        public var saw: Float = 0
        public var beyond: [material_unit_crossing] = []
    }

    public struct Tally: Sendable {
        public let kind: MaterialName?
        public let lot: MaterialName?
        public let whole: Int
        public let cut: Int
        public let area: Float
    }

    public struct Order: Sendable {
        public let kind: MaterialName?
        public let lot: MaterialName?
        public let size: SIMD3<Float>
        public let count: Int
    }

    public struct Joint: Sendable {
        public let name: MaterialName?
        public let start: SIMD2<Float>
        public let end: SIMD2<Float>
        public let bulge: Float
        public let width: Float
        public let region: Int
        public let units: (first: Int, second: Int)
    }

    public struct Zone: Sendable {
        public let name: MaterialName?
        public let number: UInt32
        public let index: Int
        public let copy: Int
    }

    public let units: [material_set_unit]
    public let corners: [material_set_corner]
    public let joints: [Joint]
    public let zones: [Zone]
    public let tallies: [Tally]
    public let orders: [Order]
    public let unplaced: Int
    public let period: SIMD2<Float>
    private let names: [UInt32: MaterialName]

    public func name(_ number: UInt32) -> MaterialName? { names[number] }
    public func outline(of unit: material_set_unit) -> ArraySlice<material_set_corner> { corners.dropFirst(Int(unit.first_corner)).prefix(Int(unit.corner_count)) }
}

extension MaterialUnits {
    @unsafe fileprivate init(_ list: material_unit_list, on walls: [MaterialWall]) {
        let given = walls.lazy.flatMap(\.zones).compactMap(\.name)
        var names = Dictionary(given.map { name in (name.number, name) }) { first, _ in first }
        @unsafe func named(_ number: UInt32, _ text: UnsafePointer<CChar>?) -> MaterialName? {
            switch names[number] {
            case let found? where found.text != nil: return found
            default:
                let made = unsafe MaterialName(number, text)
                names[number] = made
                return made
            }
        }
        units = unsafe Array(UnsafeBufferPointer(start: list.units, count: list.unit_count))
        corners = unsafe Array(UnsafeBufferPointer(start: list.corners, count: list.corner_count))
        joints = unsafe UnsafeBufferPointer(start: list.joints, count: list.joint_count).map { joint in
            unsafe Joint(
                name: named(joint.joint, joint.joint_name), start: SIMD2(joint.from.x, joint.from.y), end: SIMD2(joint.to.x, joint.to.y), bulge: joint.bulge, width: joint.width,
                region: Int(joint.region), units: (Int(joint.units.0), Int(joint.units.1)))
        }
        zones = unsafe UnsafeBufferPointer(start: list.zones, count: list.zone_count).map { zone in
            unsafe Zone(name: named(zone.named, zone.name), number: zone.zone, index: Int(zone.place) - 1, copy: Int(zone.copy))
        }
        tallies = unsafe UnsafeBufferPointer(start: list.tallies, count: list.tally_count).map { tally in
            unsafe Tally(kind: named(tally.kind, tally.kind_name), lot: named(tally.lot, tally.lot_name), whole: Int(tally.whole), cut: Int(tally.cut), area: tally.area)
        }
        orders = unsafe UnsafeBufferPointer(start: list.orders, count: list.order_count).map { order in
            unsafe Order(kind: named(order.kind, order.kind_name), lot: named(order.lot, order.lot_name), size: SIMD3(order.size), count: Int(order.count))
        }
        (unplaced, period) = unsafe (list.unplaced, SIMD2(list.`repeat`.x, list.`repeat`.y))
        self.names = names
    }
}

extension MaterialUnits.Request {
    @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> material_unit_request {
        let node = try step.map { step throws(RenderingError) in
            try RenderingError.require((0..<Int.max).contains(step), .parameters)
            return step + 1
        }
        return unsafe material_unit_request(
            regions: arena.buffer(regions), region_count: regions.count, node: node ?? 0, tile: packed_float2(x: tile.width, y: tile.height), stretch: tile.stretch, state: state, saw: saw,
            reserved: 0, beyond: arena.buffer(beyond), beyond_count: beyond.count)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecordArena {
    @unsafe fileprivate func rows<Row, List>(_ rows: [Row], at place: String, as make: (UnsafePointer<Row>?, UInt32, UInt32) -> List) throws(RenderingError) -> List {
        let count = try UInt32(whole: rows.count, at: place)
        return unsafe make(buffer(rows), count, 0)
    }
}

extension material_unit_list {
    @unsafe fileprivate var fits: Bool {
        unsafe unit_count <= unit_capacity && corner_count <= corner_capacity && joint_count <= joint_capacity && zone_count <= zone_capacity && tally_count <= tally_capacity
            && order_count <= order_capacity
    }

    @unsafe fileprivate mutating func reserve(in arena: RecordArena) {
        unsafe (units, unit_capacity) = (arena.rows(unit_count), unit_count)
        unsafe (corners, corner_capacity) = (arena.rows(corner_count), corner_count)
        unsafe (joints, joint_capacity) = (arena.rows(joint_count), joint_count)
        unsafe (zones, zone_capacity) = (arena.rows(zone_count), zone_count)
        unsafe (tallies, tally_capacity) = (arena.rows(tally_count), tally_count)
        unsafe (orders, order_capacity) = (arena.rows(order_count), order_count)
    }
}

extension MaterialBake.Instance.Given {
    public static func marks(columns: UInt32, rows: UInt32, reading letter: (SIMD2<Float>) -> UInt32) -> Self {
        Self(product(0..<rows, 0..<columns).map { row, column in material_bond_mark(letter: letter(SIMD2(material_cell_middle(column, columns), material_cell_middle(row, rows)))) })
    }

    public static func marks<Pixel>(columns: UInt32, rows: UInt32, picture: [Pixel], width: Int, letter: (Pixel) -> UInt32) throws(RenderingError) -> Self {
        try RenderingError.require(width > 0 && !picture.isEmpty && picture.count.isMultiple(of: width), .parameters)
        let height = picture.count / width
        return marks(columns: columns, rows: rows) { at in
            let x = min(Int(Double(at.x) * Double(width)), width - 1)
            let y = min(Int(Double(at.y) * Double(height)), height - 1)
            return letter(picture[y * width + x])
        }
    }

    public static func marks(columns: UInt32, rows: UInt32, path: CGPath, in frame: CGRect, stroke: CGFloat = 0, ink: UInt32, ground: UInt32) -> Self {
        let area = stroke > 0 ? path.copy(strokingWithWidth: stroke, lineCap: .round, lineJoin: .round, miterLimit: 0) : path
        return marks(columns: columns, rows: rows) { at in
            let place = CGPoint(x: frame.minX + CGFloat(at.x) * frame.width, y: frame.minY + CGFloat(at.y) * frame.height)
            return area.contains(place) ? ink : ground
        }
    }
}

extension MaterialDesign {
    @concurrent public func units(
        _ request: MaterialUnits.Request = .init(), as instance: MaterialBake.Instance? = nil, reserving estimate: (units: UInt32, edges: UInt32, groups: UInt32) = (4096, 16384, 64)
    ) async throws(RenderingError) -> MaterialUnits {
        let walls = instance?.walls ?? []
        let (zones, edges, groups) = (walls.lazy.flatMap(\.zones), Int(estimate.edges), Int(estimate.groups))
        let lots = max(groups, zones.lazy.flatMap(\.lots).count)
        var list = unsafe material_unit_list()
        unsafe (list.unit_count, list.corner_count, list.joint_count) = (Int(estimate.units), edges, edges)
        unsafe (list.zone_count, list.tally_count, list.order_count) = (max(zones.count, groups), lots, lots)
        return try unsafe asked(request, as: instance) { given, asked throws(RenderingError) in
            func read() throws(RenderingError) -> MaterialUnits? {
                try RenderingError.checkCancellation()
                return try RecordArena.with { rows throws(RenderingError) in
                    unsafe list.reserve(in: rows)
                    defer { unsafe (list.units, list.corners, list.joints, list.zones, list.tallies, list.orders) = (nil, nil, nil, nil, nil, nil) }
                    try unsafe library.settled { error in unsafe library.runtime.design_units_read(handle, given, asked, &list, error) }
                    try RenderingError.checkCancellation()
                    return unsafe list.fits ? MaterialUnits(list, on: walls) : nil
                }
            }
            return switch try read() {
            case let units?: units
            case nil: try RenderingError.require(read(), or: .refused(.init(.malformed, stating: "The unit counts changed while reading the layout")))
            }
        }
    }

    @concurrent public func starts(_ request: MaterialUnits.Request = .init(), as instance: MaterialBake.Instance) async throws(RenderingError) -> [material_unit_start] {
        let landings = Int(material_landing.middle.rawValue) + 1
        return try unsafe asked(request, as: instance) { given, asked throws(RenderingError) in
            try RenderingError.checkCancellation()
            let room = landings * landings
            return try unsafe [material_unit_start](unsafeUninitializedCapacity: room) { starts, filled throws(RenderingError) in
                var count = 0
                try unsafe library.settled { error in unsafe library.runtime.design_starts_read(handle, given, asked, starts.baseAddress, room, &count, error) }
                try RenderingError.require((0...room).contains(count), .capacity(count, limit: room))
                filled = count
            }
        }
    }

    private func asked<Answer>(
        _ request: MaterialUnits.Request, as instance: MaterialBake.Instance?, _ read: (UnsafePointer<material_instance>?, UnsafePointer<material_unit_request>) throws(RenderingError) -> Answer
    ) throws(RenderingError) -> Answer {
        try RenderingError.checkCancellation()
        _ = try library.requiredDevice
        defer { extendLifetime((self, request, instance)) }
        let answer = try RecordArena.with { arena throws(RenderingError) in try unsafe read(arena.lowered(instance, in: library), arena.value(request.record(in: arena))) }
        try RenderingError.checkCancellation()
        return answer
    }
}
