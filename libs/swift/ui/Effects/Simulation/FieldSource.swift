internal import Encoding
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldSource: Hashable, Sendable {
    associatedtype Reading: Codable & Hashable & Sendable

    var drivers: EffectDriver { get }

    func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field
}

internal struct FieldReading: PictureSource {
    let source: any FieldSource
    let reading: any Codable & Hashable & Sendable
    let cells: Int
    let drivers: EffectDriver

    init<Source: FieldSource>(_ source: Source, _ reading: Source.Reading, cells: Int) { (self.source, self.reading, self.cells, drivers) = (source, reading, cells, source.drivers) }

    var isMoving: Bool { drivers.contains(.clock) }

    func isAlike(_ other: Self) -> Bool { type(of: source) == type(of: other.source) && AnyHashable(reading) == AnyHashable(other.reading) }

    static func == (left: Self, right: Self) -> Bool { left.cells == right.cells && left.isAlike(right) && AnyHashable(left.source) == AnyHashable(right.source) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(AnyHashable(source))
        hasher.combine(AnyHashable(reading))
    }

    func field(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        func solved<Source: FieldSource>(by source: Source) throws(RenderingError) -> Field {
            switch reading as? Source.Reading {
            case let reading?: try source.looped(reading, of: textures, in: frame, into: &graph)
            case nil: throw .unmet(.requiredInput)
            }
        }
        return try solved(by: source)
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension FieldReading: Codable {
    private enum CodingKeys: CodingKey { case by, reading, cells }

    init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.of(decoder.userInfo))
        let (solver, reading): ([String: JSONValue], JSONValue) = (try stated.decode(forKey: .by), try stated.decode(forKey: .reading))
        let cells: Int = try stated.decode(forKey: .cells, default: 128)
        func made<Source: FieldSource & Decodable>(by _: Source.Type) throws(RenderingError) -> Self {
            Self(try parts.decoded(Source.self, from: DesignParts.untagged(solver, by: "solver"), at: "by"), try parts.decoded(Source.Reading.self, from: reading, at: "reading"), cells: cells)
        }
        switch parts.kind(of: solver, by: "solver") {
        case let source as any (FieldSource & Decodable).Type: self = try made(by: source)
        case .some, nil: throw RenderingError.refused(.init(.unknown, at: solver["solver"]?.text, stating: "This build has no solver named \(solver["solver"]?.text ?? "nothing")"))
        }
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        var stated = encoder.container(keyedBy: CodingKeys.self)
        switch source {
        case let source as any FieldSource & Encodable: try stated.encode(parts.tagged(source, by: "solver"), forKey: .by)
        case let source: throw RenderingError.refused(.init(.unfit, at: String(describing: type(of: source)), stating: "\(String(describing: type(of: source))) has no written form until it is Codable"))
        }
        try stated.encode(parts.encoded(reading), forKey: .reading)
        try stated.encode(cells, forKey: .cells)
    }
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
        let read: [Field] = fields + controls.map(\.following.field)
        return EffectDriver(asked + read.map(\.drivers))
    }
}

extension Field { public var drivers: EffectDriver { record.drivers.union(isMoving ? .clock : []) } }

extension PassGraph {
    internal mutating func write(
        _ targets: [FieldTarget], over box: FieldBox, extent: SIMD2<Float>? = nil, at step: SimulationStep? = nil, showing content: FieldPicture? = nil, of textures: EffectTextures,
        in frame: EffectFrame
    ) throws(RenderingError) {
        let step = step ?? SimulationStep(index: 0, time: frame.context.time, seconds: 0)
        let moment = frame.at(step.time)
        let passes = try Pass.fields(targets, over: box, extent: extent, time: frame.context.looped(step).time, shutter: step.seconds, content: content) { made throws(RenderingError) in
            try standing(for: made, in: textures, of: moment)
        }.passes
        try EffectLibrary.encode(passes, into: &self, label: "Effects.Field")
    }

    internal mutating func standing(for made: any PictureSource, in textures: EffectTextures, of frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        switch made {
        case let reading as FieldReading:
            let whole = EffectFrame(size: frame.bounds.size, context: frame.context, budget: frame.budget)
            let field = try reading.field(of: textures, in: whole, into: &self)
            return try picture(of: field, over: textures, format: .rgba16Float, in: whole)
        default:
            throw .refused(.init(.missing, at: String(describing: type(of: made)), stating: "SwiftUI alone draws this picture. State it as a CGImage, a file or a texture"))
        }
    }
}
