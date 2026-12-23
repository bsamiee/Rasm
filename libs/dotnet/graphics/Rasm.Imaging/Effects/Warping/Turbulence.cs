using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Turbulence(
    [property: Description("Rise in short sides per second")] float Rate = 0.35f,
    [property: Description("Change of the noise field per second")] float Evolution = 0.35f, int Seed = 0) : IEffect<Turbulence>, IDomains<Turbulence> {
    public static Seq<DomainRule<Turbulence>> Domains { get; } = [
        DomainRule.Of(static (Turbulence state) => state.Rate, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    [Description("Width of a cell")]
    public ShortSideLength ScaleX { get; init; } = ShortSideLength.Create(0.05f);
    [Description("Height of a cell")]
    public ShortSideLength ScaleY { get; init; } = ShortSideLength.Create(0.022f);
    [Description("Horizontal and vertical displacement in short sides")]
    public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Turbulence Default { get; } = new();

    public static EffectLook<Turbulence> HeatHaze { get; } = new(nameof(HeatHaze), Default) { Where = CoverageSource.Ramp.Default };

    public static Turbulence Underwater { get; } = new(Rate: 0.045f, Evolution: 0.24f) {
        Amount = new Vector2(1f, 0.85f) * 0.015f, ScaleX = ShortSideLength.Create(0.23f), ScaleY = ShortSideLength.Create(0.11f),
    };

    public static Turbulence OldGlass { get; } = new(Rate: 0f, Evolution: 0f) {
        Amount = new Vector2(1f, 0.55f) * 0.009f, ScaleX = ShortSideLength.Create(0.038f), ScaleY = ShortSideLength.Create(0.21f),
    };

    public EffectNeeds Needs => Amount == Vector2.Zero || this is { Rate: 0f, Evolution: 0f } ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Amount == Vector2.Zero ? Option<EffectResult>.None
            :
                from noise in new NoiseSource(Basis, ScaleX, ScaleY, DriftX: 0f, DriftY: Rate, Evolution: Evolution).Validated()
                select Some(Resampling.Displaced(new Displacement.Turbulence(
                    noise, Amount, Clock.At(context).Held.TotalSeconds, HashSeed.Of(NoiseSequence.Turbulence, Seed)), UnitPoint.Center.Vector));
}
