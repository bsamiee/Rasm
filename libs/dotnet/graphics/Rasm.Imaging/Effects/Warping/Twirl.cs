using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Twirl(float Falloff = 1f, int Arms = 0) : IEffect<Twirl> {
    public Angle Angle { get; init; } = Angle.Zero;
    public Angle ArmOffset { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Periodic };

    public static Twirl Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (float)Angle.Radians switch {
            0f => Option<PixelPass>.None,
            var turn => Some(Resampling.Displaced(input, new Displacement.Twirl(turn, Radius, Falloff, Arms, (float)ArmOffset.Radians), Center)),
        };
}
