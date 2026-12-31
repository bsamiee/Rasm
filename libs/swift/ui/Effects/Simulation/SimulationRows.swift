internal import Algorithms
public import CoreGraphics
internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import SimulationLayout

// --- [VALUES] --------------------------------------------------------------------------

private let bases: [String: [Int]] = Dictionary(
    uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap { number in
        field_kind(rawValue: number).flatMap { kind -> (String, [Int])? in
            switch unsafe field_kind_type(kind) {
            case let address?:
                let type = unsafe address.pointee
                let members = unsafe UnsafeBufferPointer(start: type.members, count: type.member_count)
                return unsafe (String(cString: type.name), members.compactMap { member in member.kind == .basis ? Int(member.offset) : nil })
            case nil: return nil
            }
        }
    })

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

public protocol RowRecord {
    associatedtype Row

    static var kind: Row { get }
    static var number: UInt32 { get }
}

extension RowRecord where Row == Self { public static var number: UInt32 { 0 } }
extension RowRecord where Row: RawRepresentable<UInt32> { public static var number: UInt32 { kind.rawValue } }

public protocol ShapedRecord: RowRecord { static var plain: Self { get } }

public struct SimulationRow<Row>: Equatable, Sendable, EffectInput {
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

    let type: UInt32
    private(set) var record: AuthoredRecord
    public private(set) var place: Place?

    public init<Record: RowRecord & BitwiseCopyable>(_ record: Record, _ members: FieldMember<Record>...) where Record.Row == Row { self.init(record, members) }

    public init<Record: ShapedRecord & BitwiseCopyable>(_ outline: Outline = .box, in region: CGRect, _ record: Record = .plain, _ members: FieldMember<Record>...) where Record.Row == Row {
        self.init(record, members, in: Place(outline: outline, region: region.standardized))
    }

    init<Record: RowRecord & BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>], in place: Place? = nil) where Record.Row == Row {
        (type, self.record, self.place) = (Record.number, AuthoredRecord(record, members), place)
    }

    var entry: (type: UInt32, record: AuthoredRecord) { (type, record) }

    private var outline: Field? {
        switch place?.outline {
        case .following(let following)?: following.field
        case .box?, .ellipse?, .ring?, nil: nil
        }
    }

    var drivers: EffectDriver { record.drivers.union(outline?.drivers ?? []) }
    var authoredColors: [EffectColor] { record.authoredColors + (outline?.authoredColors ?? []) }

    func setting(_ change: (AuthoredRecord) -> AuthoredRecord) -> Self {
        var row = self
        row.record = change(record)
        return row
    }

    func laid(over size: SIMD3<Float>, from corner: SIMD3<Float> = .zero) -> Self { place.map { place in setting { record in place.shaping(record, over: size, from: corner) } } ?? self }
}

extension SimulationRow: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.of(decoder.userInfo))
        let (name, within) = (stated["stage"]?.text ?? "Nothing", stated["within"])
        switch parts.kind(of: stated, by: "stage") as? any RowRecord.Type {
        case let row? where Self.accepts(row):
            try RenderingError.require(within == nil || row is any ShapedRecord.Type, .unfit, at: "\(name).within", stating: "\(name) has no shape to place in a region")
            (type, record) = (row.number, try parts.record(.object((stated.entries ?? [:]).filter { key, _ in key != "within" })))
            place = try within.map { within throws(RenderingError) in try parts.decoded(Place.self, from: within, at: "\(name).within") }
        case .some, nil: throw RenderingError.refused(.init(.unfit, at: name, stating: "\(name) is no row of this list"))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        let within = try place.map { place throws(RenderingError) in try parts.encoded(place) }
        try JSONValue.object(record.stated(by: parts)).stating(["stage": .string(record.name), "within": within]).encode(to: encoder)
    }

    private static func accepts<Record: RowRecord>(_: Record.Type) -> Bool { Record.Row.self == Row.self }
}

extension SimulationRow.Place {
    fileprivate func shaping(_ record: AuthoredRecord, over size: SIMD3<Float>, from corner: SIMD3<Float>) -> AuthoredRecord {
        let thinnest = 1e-3 * min(size.x, size.y)
        let half = pointwiseMax(SIMD3(Float(region.width), Float(region.height), 1) * size / 2, SIMD3(thinnest, thinnest, 0))
        let center = corner + SIMD3(Float(region.midX), Float(region.midY), 0.5) * size
        let placed = record.setting(\simulation_shape.center, to: packed_float3(center)).setting(\simulation_shape.extent, to: packed_float3(half)).setting(\simulation_shape.radius, to: Float.zero)
        func cut(open share: Float) -> AuthoredRecord {
            let figure = field_instruction(operation: .ellipse, frame: .identity, first: SIMD4(half.x, half.y, 2, share), second: .zero)
            let shape = Field.shape([field_figure(shape: figure, carried: 0)], at: field_placement(basis: .site, origin: packed_float3(center), turn: .init()))
            return placed.setting(\simulation_shape.measure, to: .distance).adding(FieldMember.field(shape, at: \simulation_shape.field))
        }
        return switch outline {
        case .box: placed
        case .ellipse: cut(open: 0)
        case .ring: cut(open: 0.98)
        case .following(let picture): placed.adding(FieldMember.field(picture.answered, at: \simulation_shape.field))
        }
    }
}

// --- [PLANS]

protocol RecordOverRows: Sendable {
    associatedtype Record

    @safe func stating<Value>(_ read: (UnsafePointer<Record>, FieldNodes) -> Value) -> Value
}

extension RecordOverRows {
    @safe func plan<Role: RawRepresentable<UInt32>>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
        showing read: (UnsafePointer<Record>, UnsafeMutablePointer<field_picture_slot>?, Int) -> Int, from pictures: Role, on device: (any MTLDevice)?, reading held: [Role: Pass.Plan.Resource?] = [:],
        writing results: [Role: Pass.Plan.Resource] = [:], making made: Set<Role> = [], stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan where Role: Hashable {
        let shown = try device.map { device throws(RenderingError) in
            try self.pictures(named: read).enumerated().map { place, picture throws(RenderingError) in
                let texture = try picture.texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
                return (try Pass.Plan.Role(pictures, offset: place), Pass.Plan.Resource?.some(.texture(texture)))
            }
        }
        return Pass.Plan(
            size: .one, reading: Pass.Plan.Role.numbered(held).merging(shown ?? []) { held, _ in held }, writing: Pass.Plan.Role.numbered(results),
            making: Set(made.map { role in Pass.Plan.Role(role) }), stream: stream, step: step, library: EffectLibrary.planLibrary
        ) { request, storage, bytes, refusal in stating { record, _ in unsafe planner(record, request, storage, bytes, refusal) } }
    }

    @safe private func pictures(named read: (UnsafePointer<Record>, UnsafeMutablePointer<field_picture_slot>?, Int) -> Int) throws(RenderingError) -> [FieldPicture] {
        let (count, written, pictures) = stating { record, nodes in
            let count = unsafe read(record, nil, 0)
            var slots = unsafe [field_picture_slot](repeating: .init(), count: count)
            let written = slots.withUnsafeMutableBufferPointer { slots in unsafe read(record, slots.baseAddress, count) }
            return unsafe (count, written, slots.map { slot in unsafe nodes.picture(in: slot) })
        }
        try RenderingError.require(written == count, .parameters)
        return try pictures.enumerated().map { place, picture throws(RenderingError) in
            try RenderingError.require(picture, or: .refused(.init(.missing, at: "pictures[\(place)]", stating: "A row of this solver names a picture it does not hold")))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    mutating func lay(
        _ fields: [Field], cells: SIMD2<Int>, over size: SIMD2<Float>, from corner: SIMD2<Float> = .zero, at step: SimulationStep, showing content: FieldPicture?, of textures: EffectTextures,
        in frame: EffectFrame
    ) throws(RenderingError) -> [Field: Field] {
        let targets = try fields.map { field throws(RenderingError) in FieldTarget(field, into: try texture(.plane(.rgba16Float, over: cells), label: "Effects.Simulation.Laid")) }
        try write(targets, over: FieldBox(size), at: step, showing: content, of: textures, in: frame)
        return Dictionary(uniqueKeysWithValues: targets.map { target in (target.field, .laid(target.texture, over: size, from: corner)) })
    }
}

extension [AuthoredRecord] { func framed(over extent: SIMD2<Float>) -> [Field] { .init(flatMap { record in record.reads.flatMap { field in field.framed(over: extent).fields } }.uniqued()) } }

extension AuthoredRecord { func stated<Record: BitwiseCopyable>(as _: Record.Type = Record.self) -> Record { unsafe bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } } }

extension Field {
    fileprivate func framed(over extent: SIMD2<Float>) -> (isShared: Bool, fields: [Field]) {
        let record = record(over: extent)
        let children = record.reads.map { field in field.framed(over: extent) }
        switch bases[record.name] {
        case let offsets? where children.allSatisfy(\.isShared):
            let isDrawn = record.pictures.contains { picture in
                switch picture.source {
                case .content, .made: true
                case .texture, .file, .image: false
                }
            }
            let isLaid = offsets.contains { offset in
                let basis = unsafe record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
                return basis == field_basis.frame.rawValue || basis == field_basis.side.rawValue
            }
            return (true, isDrawn || isLaid || children.contains { child in !child.fields.isEmpty } ? [self] : [])
        case .some, nil: return (false, children.flatMap(\.fields))
        }
    }
}
