internal import Algorithms
public import CoreGraphics
internal import Encoding
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import SimulationLayout

// --- [VALUES] --------------------------------------------------------------------------

private let bases: [String: [Int]] = Dictionary(
    uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap { number in
        field_kind(rawValue: number).map { kind -> (String, [Int]) in
            let members = unsafe UnsafeBufferPointer(start: field_kind_type(kind).pointee.members, count: field_kind_type(kind).pointee.member_count)
            return unsafe (String(cString: field_kind_type(kind).pointee.name), members.filter { member in member.kind == .basis }.map { member in Int(member.offset) })
        }
    })

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

public protocol RowRecord {
    associatedtype Row

    static var kind: Row { get }
    static var number: UInt32 { get }
}

public protocol ShapedRecord: RowRecord { static var plain: Self { get } }

public struct SimulationRow<Row>: Equatable, Sendable {
    @TaggedCodable(tag: "kind") public enum Outline: Equatable, Sendable {
        case box
        case ellipse
        case ring
        case following(_ following: Following)
    }

    @DefaultedCodable public struct Place: Equatable, Sendable {
        public var outline: Outline
        public var region: CGRect
    }

    internal let type: UInt32
    internal private(set) var record: AuthoredRecord
    public private(set) var place: Place?

    public init<Record: RowRecord & BitwiseCopyable>(_ record: Record, _ members: FieldMember<Record>...) where Record.Row == Row { self.init(record, members) }

    public init<Record: ShapedRecord & BitwiseCopyable>(_ outline: Outline = .box, in region: CGRect, _ record: Record = .plain, _ members: FieldMember<Record>...) where Record.Row == Row {
        self.init(record, members, in: Place(outline: outline, region: region.standardized))
    }

    internal init<Record: RowRecord & BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>], in place: Place? = nil) where Record.Row == Row {
        (type, self.record, self.place) = (Record.number, AuthoredRecord(record, members), place)
    }

    internal var entry: (type: UInt32, record: AuthoredRecord) { (type, record) }

    internal func setting(_ change: (AuthoredRecord) -> AuthoredRecord) -> Self {
        var row = self
        row.record = change(record)
        return row
    }

    internal func laid(over size: SIMD3<Float>, from corner: SIMD3<Float> = .zero) -> Self { place.map { place in setting { record in place.shaping(record, over: size, from: corner) } } ?? self }
}

// --- [PLANS]

internal struct PlanRole: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }

    init(_ role: some RawRepresentable<UInt32>) { rawValue = role.rawValue }
}

internal protocol RecordOverRows: Sendable {
    associatedtype Record

    @safe func stating<Value>(_ read: (UnsafePointer<Record>, FieldNodes) -> Value) -> Value
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension SimulationRow: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder).entries ?? [:], DesignParts.of(decoder.userInfo))
        let (name, within) = (stated["stage"]?.text ?? "Nothing", stated["within"])
        switch (parts.kind(of: stated, by: "stage") as? any RowRecord.Type).flatMap({ record in Self.number(of: record) }) {
        case let number?:
            (type, record) = (number, try parts.record(stated.filter { key, _ in key != "within" }))
            place = try within.map { within throws(RenderingError) in try parts.decoded(Place.self, from: within, at: "\(name).within") }
        case nil: throw RenderingError.refused(.init(.unfit, at: name, stating: "\(name) is no row of this list"))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        let within = try place.map { place throws(RenderingError) in try parts.encoded(place) }
        let around: [String: JSONValue?] = ["stage": .string(record.name), "within": within]
        try JSONValue.object(record.stated(by: parts).merging(around.compactMapValues(\.self)) { _, around in around }).encode(to: encoder)
    }

    private static func number<Record: RowRecord>(of _: Record.Type) -> UInt32? { Record.Row.self == Row.self ? Record.number : nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RowRecord where Row == Self { public static var number: UInt32 { 0 } }

extension RowRecord where Row: RawRepresentable<UInt32> { public static var number: UInt32 { kind.rawValue } }

extension SimulationRow.Place {
    fileprivate func shaping(_ record: AuthoredRecord, over size: SIMD3<Float>, from corner: SIMD3<Float>) -> AuthoredRecord {
        let thinnest = 1e-3 * min(size.x, size.y)
        let half = pointwiseMax(SIMD3(Float(region.width), Float(region.height), 1) * size / 2, SIMD3(thinnest, thinnest, 0))
        let center = corner + SIMD3(Float(region.midX), Float(region.midY), 0.5) * size
        let placed = record.setting(\simulation_shape.center, to: packed_float3(center)).setting(\simulation_shape.extent, to: packed_float3(half)).setting(\simulation_shape.radius, to: Float.zero)
        func cut(open share: Float) -> AuthoredRecord {
            let figure = metal_field_instruction_parameters(operation: .ellipse, frame: .identity, first: SIMD4(half.x, half.y, 2, share), second: .zero)
            let shape = Field.shape([field_figure(shape: figure, carried: 0)], at: field_placement(basis: .site, origin: packed_float3(center), turn: .init()))
            return placed.setting(\simulation_shape.measure, to: .distance).holding(shape, at: \simulation_shape.field)
        }
        return switch outline {
        case .box: placed
        case .ellipse: cut(open: 0)
        case .ring: cut(open: 0.98)
        case .following(let picture): placed.holding(picture.answered, at: \simulation_shape.field)
        }
    }
}

extension RecordOverRows {
    @safe internal func plan<Role: RawRepresentable<UInt32>>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
        showing read: (UnsafePointer<Record>, UnsafeMutablePointer<field_picture_slot>?, Int) -> Int, from pictures: Role, on device: (any MTLDevice)?, reading held: [Role: Pass.Plan.Resource?] = [:],
        writing results: [Role: Pass.Plan.Resource] = [:], making made: Set<Role> = [], stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan where Role: Hashable {
        func numbered<Value>(_ given: [Role: Value]) -> [PlanRole: Value] { Dictionary(uniqueKeysWithValues: given.map { role, value in (PlanRole(role), value) }) }
        let shown = try device.map { device throws(RenderingError) in
            try pictures(named: read).enumerated().map { place, picture throws(RenderingError) in
                let texture = try picture.texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
                return (PlanRole(rawValue: pictures.rawValue + UInt32(place)), Pass.Plan.Resource?.some(.texture(texture)))
            }
        }
        return Pass.Plan(
            size: .one, reading: numbered(held).merging(shown ?? []) { held, _ in held }, writing: numbered(results), making: Set(made.map { role in PlanRole(role) }), stream: stream, step: step,
            library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in stating { record, _ in unsafe planner(record, request, storage, bytes, refusal) } }
    }

    @safe private func pictures(named read: (UnsafePointer<Record>, UnsafeMutablePointer<field_picture_slot>?, Int) -> Int) -> [FieldPicture] {
        stating { record, nodes in
            let count = unsafe read(record, nil, 0)
            var slots = unsafe [field_picture_slot](repeating: .init(), count: count)
            _ = slots.withUnsafeMutableBufferPointer { slots in unsafe read(record, slots.baseAddress, count) }
            return unsafe slots.compactMap { slot in unsafe nodes.picture(in: slot) }
        }
    }
}

extension FieldLists {
    internal init(stating rows: [[(type: UInt32, record: AuthoredRecord)]], under conditions: FieldConditions, types: FieldTypes = .shared) throws(RenderingError) {
        self = try Result { () throws(FieldRefusal) in try Self(rows, under: conditions, types: types) }.mapError { refusal in RenderingError(refusal) }.get()
    }
}

// --- [FRAMES]

extension PassGraph {
    internal mutating func lay(
        _ fields: [Field], cells: SIMD2<Int>, over size: SIMD2<Float>, from corner: SIMD2<Float> = .zero, at step: SimulationStep, showing content: FieldPicture?, of textures: EffectTextures,
        in frame: EffectFrame
    ) throws(RenderingError) -> [Field: Field] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: cells.x, height: cells.y, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        let targets = try fields.map { field throws(RenderingError) in FieldTarget(field, into: try texture(descriptor, label: "Effects.Simulation.Laid")) }
        try write(targets, over: FieldBox(size), at: step, showing: content, of: textures, in: frame)
        return Dictionary(uniqueKeysWithValues: targets.map { target in (target.field, .laid(target.texture, over: size, from: corner)) })
    }
}

extension [AuthoredRecord] { internal func framed(over extent: SIMD2<Float>) -> [Field] { Array(flatMap { record in record.below.flatMap { field in field.framed(over: extent) } }.uniqued()) } }

extension AuthoredRecord {
    fileprivate var below: [Field] { fields + controls.map(\.following.field) }

    internal func stated<Record: BitwiseCopyable>(as _: Record.Type = Record.self) -> Record { unsafe bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } }
}

extension Field {
    private struct Contents {
        let isFramed: Bool
        let isShared: Bool

        func beside(_ other: Self) -> Self { Self(isFramed: isFramed || other.isFramed, isShared: isShared && other.isShared) }
    }

    private func contents(over extent: SIMD2<Float>) -> Contents {
        let record = record(over: extent)
        let isDrawn = record.pictures.contains { picture in
            switch picture.source {
            case .content, .made: true
            case .texture, .file, .image: false
            }
        }
        let isLaid = bases[record.name, default: []].contains { offset in
            let basis = unsafe record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return basis == field_basis.frame.rawValue || basis == field_basis.side.rawValue
        }
        return record.below.reduce(Contents(isFramed: isDrawn || isLaid, isShared: bases[record.name] != nil)) { held, next in held.beside(next.contents(over: extent)) }
    }

    fileprivate func framed(over extent: SIMD2<Float>) -> [Field] {
        let contents = contents(over: extent)
        return switch (contents.isFramed, contents.isShared) {
        case (false, _): []
        case (true, true): [self]
        case (true, false): record(over: extent).below.flatMap { field in field.framed(over: extent) }
        }
    }
}
