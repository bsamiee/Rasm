using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Twirl(float Falloff = 1f, int Arms = 0) : IEffect<Twirl>, IDomains<Twirl> {
    public static Seq<DomainRule<Twirl>> Domains { get; } = [
        DomainRule.Of(static (Twirl state) => state.Angle, static _ => Scale.Angle with { Usual = Some((-double.Tau, double.Tau)) }),
    ];

    public Angle Angle { get; init; } = Angle.FromDegrees(60);
    public Angle ArmOffset { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Twirl Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Angle.Radians switch {
            0f => Option<EffectResult>.None,
            _ when (float)Radius is 0f => Option<EffectResult>.None,
            var turn => Some(Resampling.Displaced(new Displacement.Twirl(turn, Radius, Falloff, Arms, (float)ArmOffset.Radians), Center)),
        };
}

public sealed record Bulge(float Amount = 0.35f) : IEffect<Bulge>, IDomains<Bulge> {
    public static Seq<DomainRule<Bulge>> Domains { get; } = [
        DomainRule.Of(static (Bulge state) => state.Amount, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public BulgeMode Mode { get; init; } = BulgeMode.Round;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Bulge Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Amount switch {
            0f => Option<EffectResult>.None,
            _ when (float)Radius is 0f => Option<EffectResult>.None,
            _ => Some(Resampling.Displaced(new Displacement.Bulge(Amount, Mode.Axes, Radius), Center)),
        };
}

[SmartEnum<string>]
public sealed partial class BulgeMode {
    public static readonly BulgeMode Round = new("round", Vector2.One);
    public static readonly BulgeMode Horizontal = new("horizontal", Vector2.UnitX);
    public static readonly BulgeMode Vertical = new("vertical", Vector2.UnitY);

    public Vector2 Axes { get; }
}
