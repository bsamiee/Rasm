namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class LaidSurfaces(Seq<ReachedSurface> rows, HashMap<Guid, TexturePlacement> mappings) {
    public Seq<ReachedSurface> Rows { get; } = rows;
    public HashMap<Guid, TexturePlacement> Mappings { get; } = mappings;
}

public interface ISurfacePainter {
    IO<Seq<ReachedSurface>> Paint(MaterialAppearance appearance, LaidSurfaces surfaces);

    IO<Unit> Clear { get; }
}
