public import MaterialsLayout
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field {
    public static func property(_ property: material_property, of surface: Material? = nil) -> Self { Self(AuthoredRecord(material_reading(property: property, surface: surface?.number ?? 0))) }

    public static func shelter(within radius: Float, of surface: Material? = nil) -> Self {
        Self(AuthoredRecord(material_shelter(map: .init(), pieces: .init(), radius: radius, surface: surface?.number ?? 0)))
    }

    public static func curvature(over radius: Float, of surface: Material? = nil) -> Self {
        Self(AuthoredRecord(material_curvature(map: .init(), pieces: .init(), radius: radius, surface: surface?.number ?? 0)))
    }

    public static func facing(lean: Float = 0, heading: Float = 0, of surface: Material? = nil) -> Self {
        Self(AuthoredRecord(material_facing(lean: lean, heading: heading, surface: surface?.number ?? 0)))
    }

    public static func edge(of surface: Material? = nil) -> Self { Self(AuthoredRecord(material_edge(surface: surface?.number ?? 0))) }

    public static func pieceSide(facing direction: Float, of surface: Material? = nil) -> Self { Self(AuthoredRecord(material_piece_side(direction: direction, surface: surface?.number ?? 0))) }

    public static func draw(
        for source: material_identity_source = .element, seed: UInt32 = 0, named word: UInt32 = 0, alikeWithin reach: Float = 0, coherence: Float = 0, of surface: Material? = nil
    ) -> Self { Self(AuthoredRecord(material_identity(source: source, named: word, seed: seed, reach: reach, coherence: coherence, surface: surface?.number ?? 0))) }
}
