using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Kaleidoscope([property: Range(1, int.MaxValue)] int Mirrors = 3, [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<Kaleidoscope> {
    public Angle Rotation { get; init; } = Angle.FromDegrees(90);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Mirror };

    public static Kaleidoscope Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Displacement.Kaleidoscope.Validated(Mirrors, (float)Rotation.Radians, Zoom).Map(mirrors => Some(Resampling.Displaced(input, mirrors, Center)));
}
