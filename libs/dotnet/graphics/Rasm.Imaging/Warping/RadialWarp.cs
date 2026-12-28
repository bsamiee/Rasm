using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Twirl(float Falloff = 1f, int Arms = 0) : Displacement(WrapMode.Mirror), IEffect<Twirl>, IDomains<Twirl> {
    public static Seq<DomainRule<Twirl>> Domains { get; } = [
        DomainRule.Of(static (Twirl state) => state.Angle, static _ => Scale.Angle with { Usual = Some((-double.Tau, double.Tau)) }),
    ];

    public Angle Angle { get; init; } = Angle.FromDegrees(60);
    public Angle ArmOffset { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    public static Twirl Default { get; } = new();

    public override bool Idle => (float)Angle.Radians is 0f || (float)Radius is 0f;
}

public sealed record Bulge(float Amount = 0.35f) : Displacement(WrapMode.Clamp), IEffect<Bulge>, IDomains<Bulge> {
    public static Seq<DomainRule<Bulge>> Domains { get; } = [
        DomainRule.Of(static (Bulge state) => state.Amount, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    [Description("Share of the bulge across and down, both for a ball and one for a cylinder")]
    public Vector2 Axes { get; init; } = Vector2.One;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    public static Bulge Default { get; } = new();
    public static Bulge Horizontal { get; } = new() { Axes = Vector2.UnitX };
    public static Bulge Vertical { get; } = new() { Axes = Vector2.UnitY };

    public override bool Idle => Amount is 0f || (float)Radius is 0f;
}
