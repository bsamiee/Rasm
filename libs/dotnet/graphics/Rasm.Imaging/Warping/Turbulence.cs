using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Turbulence(int Seed = 0) : Displacement(WrapMode.Clamp), IEffect<Turbulence>, IDomains<Turbulence> {
    public static Seq<DomainRule<Turbulence>> Domains { get; } = [
        DomainRule.Of(static (Turbulence state) => state.Noise.DriftY, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public NoiseSource Noise { get; init; } = new(
        NoiseBasis.Perlin.Default, ShortSideLength.Create(0.05f), ShortSideLength.Create(0.022f), DriftX: 0f, DriftY: 0.35f, Evolution: 0.35f);

    [Description("Horizontal and vertical displacement in short sides")]
    public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public static Turbulence Default { get; } = new();

    public static EffectLook<Turbulence> HeatHaze { get; } = new(nameof(HeatHaze), Default) { Where = CoverageSource.Ramp.Default };

    public static Turbulence Underwater { get; } = new() {
        Amount = new Vector2(1f, 0.85f) * 0.015f,
        Noise = Default.Noise with { ScaleX = ShortSideLength.Create(0.23f), ScaleY = ShortSideLength.Create(0.11f), DriftY = 0.045f, Evolution = 0.24f },
    };

    public static Turbulence OldGlass { get; } = new() {
        Amount = new Vector2(1f, 0.55f) * 0.009f,
        Noise = Default.Noise with { ScaleX = ShortSideLength.Create(0.038f), ScaleY = ShortSideLength.Create(0.21f), DriftY = 0f, Evolution = 0f },
    };

    public override bool Idle => Amount == Vector2.Zero;

    private protected override Option<EffectClock> Moving => Noise.Animated ? Some(Clock) : None;

    private protected override int Variation => Seed;

    private protected override Fin<Unit> Admitted => Noise.Validated().Map(static _ => unit);
}
