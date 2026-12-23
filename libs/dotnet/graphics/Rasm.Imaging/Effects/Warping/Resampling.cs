using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Resampling(Sampling Sampling, WrapMode Wrap) {
    public static Resampling Default { get; } = new(Sampling.Linear, WrapMode.Mirror);

    public (WrapMode Across, WrapMode Down) Edges => (Wrap, Wrap);

    public EffectResult Displaced(Displacement field, Vector2 center) => new EffectResult.Movement(new CoordinateMap.Displacement(field, center, Sampling, Edges));
}
