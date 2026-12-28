internal import Concurrency
public import CoreGraphics
public import MaterialsLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WALLS]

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

// --- [LISTS]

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
    public func outline(of unit: material_set_unit) -> ArraySlice<material_set_corner> { corners[Int(unit.first_corner)..<Int(unit.first_corner + unit.corner_count)] }
}

// --- [READING]

private struct UnitRoom {
    static let usual = Self(units: 4096, corners: 16384, joints: 16384, zones: 64, tallies: 64, orders: 64)

    let units: Int
    let corners: Int
    let joints: Int
    let zones: Int
    let tallies: Int
    let orders: Int

    func holds(_ found: Self) -> Bool {
        let pairs = [(found.units, units), (found.corners, corners), (found.joints, joints), (found.zones, zones), (found.tallies, tallies), (found.orders, orders)]
        return pairs.allSatisfy { count, room in count <= room }
    }

    @unsafe func list(in arena: RecordArena) -> material_unit_list {
        var list = unsafe material_unit_list()
        unsafe (list.units, list.unit_capacity) = (arena.rows(units), units)
        unsafe (list.corners, list.corner_capacity) = (arena.rows(corners), corners)
        unsafe (list.joints, list.joint_capacity) = (arena.rows(joints), joints)
        unsafe (list.zones, list.zone_capacity) = (arena.rows(zones), zones)
        unsafe (list.tallies, list.tally_capacity) = (arena.rows(tallies), tallies)
        unsafe (list.orders, list.order_capacity) = (arena.rows(orders), orders)
        return unsafe list
    }
}

extension UnitRoom {
    @unsafe init(_ list: material_unit_list) {
        unsafe self.init(units: list.unit_count, corners: list.corner_count, joints: list.joint_count, zones: list.zone_count, tallies: list.tally_count, orders: list.order_count)
    }
}

extension MaterialUnits {
    @unsafe fileprivate init(_ list: material_unit_list, on walls: [MaterialWall]) {
        let given = Self.numbered(walls.flatMap(\.zones).compactMap(\.name).filter { name in name.text != nil })
        units = unsafe Array(UnsafeBufferPointer(start: list.units, count: list.unit_count))
        corners = unsafe Array(UnsafeBufferPointer(start: list.corners, count: list.corner_count))
        joints = unsafe UnsafeBufferPointer(start: list.joints, count: list.joint_count).map { joint in
            unsafe Joint(
                name: MaterialName(joint.joint, joint.joint_name), start: SIMD2(joint.from.x, joint.from.y), end: SIMD2(joint.to.x, joint.to.y), bulge: joint.bulge, width: joint.width,
                region: Int(joint.region), units: (Int(joint.units.0), Int(joint.units.1)))
        }
        zones = unsafe UnsafeBufferPointer(start: list.zones, count: list.zone_count).map { zone in
            unsafe Zone(name: MaterialName(zone.named, zone.name).map { name in given[name.number] ?? name }, number: zone.zone, index: Int(zone.place) - 1, copy: Int(zone.copy))
        }
        tallies = unsafe UnsafeBufferPointer(start: list.tallies, count: list.tally_count).map { tally in
            unsafe Tally(kind: MaterialName(tally.kind, tally.kind_name), lot: MaterialName(tally.lot, tally.lot_name), whole: Int(tally.whole), cut: Int(tally.cut), area: tally.area)
        }
        orders = unsafe UnsafeBufferPointer(start: list.orders, count: list.order_count).map { order in
            unsafe Order(kind: MaterialName(order.kind, order.kind_name), lot: MaterialName(order.lot, order.lot_name), size: SIMD3(order.size), count: Int(order.count))
        }
        (unplaced, period) = unsafe (list.unplaced, SIMD2(list.`repeat`.x, list.`repeat`.y))
        names = Self.numbered(tallies.flatMap { tally in [tally.kind, tally.lot].compactMap(\.self) })
    }

    private static func numbered(_ names: [MaterialName]) -> [UInt32: MaterialName] { Dictionary(names.map { name in (name.number, name) }) { first, _ in first } }
}

// --- [LOWERING]

extension MaterialUnits.Request {
    @unsafe fileprivate func record(in arena: RecordArena) -> material_unit_request {
        unsafe material_unit_request(
            regions: arena.buffer(regions), region_count: regions.count, node: step.map { step in step + 1 } ?? 0, tile: packed_float2(x: tile.width, y: tile.height), stretch: tile.stretch,
            state: state, saw: saw, reserved: 0, beyond: arena.buffer(beyond), beyond_count: beyond.count)
    }
}

extension MaterialWall {
    @unsafe func record(in arena: RecordArena) -> material_unit_object {
        let zones = unsafe zones.map { zone in unsafe zone.record(in: arena) }
        return unsafe material_unit_object(
            lines: material_wall_line_rows(first: arena.buffer(lines), count: UInt32(lines.count), offset: 0),
            face: face, low: packed_float3(low), high: packed_float3(high), object: object,
            choices: material_unit_choice_rows(first: arena.buffer(choices), count: UInt32(choices.count), offset: 0),
            edges: material_set_corner_rows(first: arena.buffer(outline), count: UInt32(outline.count), offset: 0),
            zones: material_zone_rows(first: arena.buffer(zones), count: UInt32(zones.count), offset: 0), left: left, right: right, shared: UInt32(clamping: fewestPieces), reserved: 0)
    }
}

extension MaterialWall.Zone {
    @unsafe fileprivate func record(in arena: RecordArena) -> material_zone {
        var record = unsafe material_zone()
        unsafe record.name = name?.number ?? 0
        unsafe record.curve = material_curve_corner_rows(first: arena.buffer(curve), count: UInt32(curve.count), offset: 0)
        unsafe record.rings = material_ring_rows(first: arena.buffer(rings), count: UInt32(rings.count), offset: 0)
        unsafe record.lots = material_lot_rows(first: arena.buffer(lots), count: UInt32(lots.count), offset: 0)
        unsafe (record.vault, record.aim_along) = (vault, aimAlong)
        unsafe record.limits = material_zone_limit_rows(first: arena.buffer(limits), count: UInt32(limits.count), offset: 0)
        unsafe (record.place, record.step) = (packed_float2(x: place.x, y: place.y), packed_float2(x: step.x, y: step.y))
        unsafe (record.columns, record.rows) = (UInt32(clamping: columns), UInt32(clamping: rows))
        unsafe (record.span, record.turn, record.jamb, record.aim) = (span, turn, jamb, aim)
        unsafe (record.closed, record.panel) = (isClosed ? 1 : 0, isPanel ? 1 : 0)
        unsafe (record.haunch, record.far_center) = (haunch, farCenter)
        return unsafe record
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
}

extension MaterialWall: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        let rows = one.outline.elementsEqual(other.outline, by: identical) && one.choices.elementsEqual(other.choices, by: identical) && one.zones == other.zones
        let ends = identical(one.left, other.left) && identical(one.right, other.right)
        let box = (one.face, one.low, one.high) == (other.face, other.low, other.high)
        return rows && ends && box && one.lines.elementsEqual(other.lines, by: identical) && (one.object, one.fewestPieces) == (other.object, other.fewestPieces)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake.Instance.Given {
    public static func marks(columns: UInt32, rows: UInt32, reading letter: (SIMD2<Float>) -> UInt32) -> Self {
        let marks = (0..<rows).flatMap { row in
            let y = material_cell_middle(row, rows)
            return (0..<columns).map { column in material_bond_mark(letter: letter(SIMD2(material_cell_middle(column, columns), y))) }
        }
        return Self(marks)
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
    @concurrent public func units(_ request: MaterialUnits.Request = .init(), as instance: MaterialBake.Instance? = nil) async throws(RenderingError) -> MaterialUnits {
        try RenderingError.checkCancellation()
        return try listed(request, as: instance, in: .usual)
    }

    @concurrent public func starts(_ request: MaterialUnits.Request = .init(), as instance: MaterialBake.Instance) async throws(RenderingError) -> [material_unit_start] {
        try RenderingError.checkCancellation()
        return try started(request, as: instance, room: 16)
    }

    private func listed(_ request: MaterialUnits.Request, as instance: MaterialBake.Instance?, in room: UnitRoom) throws(RenderingError) -> MaterialUnits {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, instance, arena)) {} }
        let (given, asked) = try unsafe (arena.lowered(instance, in: library), arena.copy(CollectionOfOne(request.record(in: arena))))
        var list = unsafe room.list(in: arena)
        try unsafe library.runtime.settled { error in unsafe library.runtime.design_units_read(handle, given, asked, &list, error) }
        let found = unsafe UnitRoom(list)
        return try unsafe room.holds(found) ? MaterialUnits(list, on: instance?.walls ?? []) : listed(request, as: instance, in: found)
    }

    private func started(_ request: MaterialUnits.Request, as instance: MaterialBake.Instance, room: Int) throws(RenderingError) -> [material_unit_start] {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, instance, arena)) {} }
        let (given, asked) = try unsafe (arena.lowered(instance, in: library), arena.copy(CollectionOfOne(request.record(in: arena))))
        var starts = [material_unit_start](repeating: material_unit_start(), count: room)
        var count = 0
        try unsafe library.runtime.settled { error in unsafe library.runtime.design_starts_read(handle, given, asked, &starts, room, &count, error) }
        return try count <= room ? Array(starts.prefix(count)) : started(request, as: instance, room: count)
    }
}

extension RecordArena { @unsafe fileprivate func rows<Row>(_ count: Int) -> UnsafeMutablePointer<Row> { unsafe room(count * MemoryLayout<Row>.stride).bindMemory(to: Row.self, capacity: count) } }
