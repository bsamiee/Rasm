using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public abstract partial record ProceduralField {
    public sealed record DepthMeters(PixelPass Distances, float Meters) : ProceduralField;

    public sealed record UnitNormals(PixelPass Sums) : ProceduralField;
}
