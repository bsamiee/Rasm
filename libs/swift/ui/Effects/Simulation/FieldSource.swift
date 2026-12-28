internal import ConcurrencyExtras
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldSource: Hashable, Sendable {
    associatedtype Reading: Hashable & Sendable

    var drivers: EffectDriver { get }

    func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field
}

internal struct FieldReading: PictureSource {
    private struct Subject<Source: FieldSource>: Hashable, Sendable {
        let source: Source
        let reading: Source.Reading
    }

    struct Kind: Hashable, Sendable {
        let source: ObjectIdentifier
        let reading: ConcurrencyExtras.AnyHashableSendable
    }

    let drivers: EffectDriver
    let cells: Int
    let kind: Kind
    private let subject: ConcurrencyExtras.AnyHashableSendable
    private let solve: @Sendable (EffectTextures, EffectFrame, inout PassGraph) throws(RenderingError) -> Field

    init<Source: FieldSource>(_ source: Source, _ reading: Source.Reading, cells: Int) {
        drivers = source.drivers
        kind = Kind(source: ObjectIdentifier(Source.self), reading: ConcurrencyExtras.AnyHashableSendable(reading))
        self.cells = cells
        subject = ConcurrencyExtras.AnyHashableSendable(Subject(source: source, reading: reading))
        solve = { textures, frame, graph throws(RenderingError) in try source.looped(reading, of: textures, in: frame, into: &graph) }
    }

    var isMoving: Bool { drivers.contains(.clock) }

    static func == (left: Self, right: Self) -> Bool { left.subject == right.subject && left.cells == right.cells }

    func hash(into hasher: inout Hasher) { hasher.combine(subject) }

    func field(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field { try solve(textures, frame, &graph) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldSource {
    public func reading(_ reading: Reading, unit: parameter_unit = parameter_unit_one, cells: Int = 128) -> Field {
        .picture(.made(FieldReading(self, reading, cells: cells), holds: .data), unit: unit)
    }
}

extension AuthoredRecord {
    internal var drivers: EffectDriver {
        let asked = pictures.map { picture -> EffectDriver in
            switch picture.source {
            case .made(let reading as FieldReading): reading.drivers
            case .content, .texture, .file, .image, .made: []
            }
        }
        return EffectDriver(asked + (fields + controls.map(\.following.field)).map(\.drivers))
    }
}

extension Field { public var drivers: EffectDriver { record.drivers.union(isMoving ? .clock : []) } }

extension PassGraph {
    internal mutating func standing(for made: any PictureSource, in textures: EffectTextures, of frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        switch made {
        case let reading as FieldReading:
            let whole = EffectFrame(size: frame.bounds.size, context: frame.context, budget: frame.budget)
            let field = try reading.field(of: textures, in: whole, into: &self)
            return try picture(of: field, over: textures, format: .rgba16Float, in: whole)
        default: return try textures.standingIn(for: made)
        }
    }
}
