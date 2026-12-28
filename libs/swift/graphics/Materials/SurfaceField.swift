public import MaterialsLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceField: Hashable, Sendable {
    let field: Field

    public init(_ field: Field) { self.field = field }

    private init<Record: BitwiseCopyable>(_ record: Record, off surface: Material?, at member: WritableKeyPath<Record, UInt32>) {
        var record = record
        record[keyPath: member] = surface?.number ?? 0
        field = Field(AuthoredRecord(record))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

extension SurfaceField {
    public static func property(_ property: material_property, of surface: Material? = nil) -> Self { Self(material_reading(property: property, surface: 0), off: surface, at: \.surface) }

    public static func shelter(within radius: Float, of surface: Material? = nil) -> Self {
        Self(material_shelter(map: .init(), pieces: .init(), radius: radius, surface: 0), off: surface, at: \.surface)
    }

    public static func curvature(over radius: Float, of surface: Material? = nil) -> Self {
        Self(material_curvature(map: .init(), pieces: .init(), radius: radius, surface: 0), off: surface, at: \.surface)
    }

    public static func facing(lean: Float = 0, heading: Float = 0, of surface: Material? = nil) -> Self {
        Self(material_facing(lean: lean, heading: heading, surface: 0), off: surface, at: \.surface)
    }

    public static func edge(of surface: Material? = nil) -> Self { Self(material_edge(surface: 0), off: surface, at: \.surface) }

    public static func pieceSide(facing direction: Float, of surface: Material? = nil) -> Self { Self(material_piece_side(direction: direction, surface: 0), off: surface, at: \.surface) }

    public static func draw(
        for source: material_identity_source = material_identity_source_element, seed: UInt32 = 0, named word: UInt32 = 0, alikeWithin reach: Float = 0, coherence: Float = 0,
        of surface: Material? = nil
    ) -> Self { Self(material_identity(source: source, named: word, seed: seed, reach: reach, coherence: coherence, surface: 0), off: surface, at: \.surface) }
}

// --- [COMBINATIONS]

extension SurfaceField {
    public func combined(
        _ operation: field_operation, with other: Self, lanes: (first: field_lane, second: field_lane) = (.each, .each), share: Float = 1, softness: Float = 0, within mask: Self? = nil
    ) -> Self { Self(field.combined(operation, with: other.field, lanes: lanes, share: share, softness: softness, within: mask?.field)) }

    public func combined(
        _ operation: field_operation, with other: Field, lanes: (first: field_lane, second: field_lane) = (.each, .each), share: Float = 1, softness: Float = 0, within mask: Self? = nil
    ) -> Self { combined(operation, with: Self(other), lanes: lanes, share: share, softness: softness, within: mask) }

    public var inverted: Self { Self(field.inverted) }
}
