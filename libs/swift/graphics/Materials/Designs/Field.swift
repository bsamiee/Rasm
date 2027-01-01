public import MaterialsLayout
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field {
    private init<Record: BitwiseCopyable>(reading surface: Material?, _ record: (UInt32) -> Record) { self.init(AuthoredRecord(record(surface?.number ?? 0))) }

    public static func property(_ property: material_property, of surface: Material? = nil) -> Self { Self(reading: surface) { material_reading(property: property, surface: $0) } }

    public static func shelter(within radius: Float, of surface: Material? = nil) -> Self { Self(reading: surface) { material_shelter(map: .init(), pieces: .init(), radius: radius, surface: $0) } }

    public static func curvature(over radius: Float, of surface: Material? = nil) -> Self { Self(reading: surface) { material_curvature(map: .init(), pieces: .init(), radius: radius, surface: $0) } }

    public static func facing(lean: Float = 0, heading: Float = 0, of surface: Material? = nil) -> Self { Self(reading: surface) { material_facing(lean: lean, heading: heading, surface: $0) } }

    public static func edge(of surface: Material? = nil) -> Self { Self(reading: surface) { material_edge(surface: $0) } }

    public static func pieceSide(facing direction: Float, of surface: Material? = nil) -> Self { Self(reading: surface) { material_piece_side(direction: direction, surface: $0) } }

    public static func draw(
        for source: material_identity_source = .element, seed: UInt32 = 0, named word: UInt32 = 0, alikeWithin reach: Float = 0, coherence: Float = 0, of surface: Material? = nil
    ) -> Self { Self(reading: surface) { material_identity(source: source, named: word, seed: seed, reach: reach, coherence: coherence, surface: $0) } }
}
