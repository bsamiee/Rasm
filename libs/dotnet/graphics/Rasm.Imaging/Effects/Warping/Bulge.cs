using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bulge(float Amount = 0f) : IEffect<Bulge> {
    public BulgeMode Mode { get; init; } = BulgeMode.Round;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Bulge Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Amount switch {
            0f => Option<PixelPass>.None,
            _ => Some(Resampling.Displaced(input, new Displacement.Bulge(Amount, Mode.Axes, Radius), Center)),
        };
}

[SmartEnum<string>]
public sealed partial class BulgeMode {
    public static readonly BulgeMode Round = new("round", Vector2.One);
    public static readonly BulgeMode Horizontal = new("horizontal", Vector2.UnitX);
    public static readonly BulgeMode Vertical = new("vertical", Vector2.UnitY);

    public Vector2 Axes { get; }
}
