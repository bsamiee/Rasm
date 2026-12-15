using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Resampling(Sampling Sampling, WrapMode Wrap) {
    public static Resampling Default { get; } = new(Sampling.Linear, WrapMode.Black);

    public (WrapMode Across, WrapMode Down) Edges => (Wrap, Wrap);

    public PixelPass Displaced(PixelPass input, Displacement field, Vector2 center) => input.Through(new CoordinateMap.Displacement(field, center, Sampling, Edges));
}
