using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public abstract partial record ProceduralField {
    public sealed record GlitchOffsets(Vector2 Block, Vector2 Shift, float Jitter, float Density, float Tear, float TearPeriod, HashSeed Seed) : ProceduralField;

    public sealed record GlitchCorruption(PixelPass Planes, Vector2 Block, float Density, float Luma, float Chroma, HashSeed Seed) : ProceduralField;

    public sealed record VideoSync(
        int Lines, float Interlace, float Jitter, ImmutableArray<double> JitterTaps, float Wrinkle, float WrinkleBand, float Switching, float SwitchBand, float Crest, float Bounce, HashSeed Seed)
        : ProceduralField;
}
