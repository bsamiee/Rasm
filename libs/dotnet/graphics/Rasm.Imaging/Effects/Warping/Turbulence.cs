using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Turbulence(float Rate = 0f, int Seed = 0) : IEffect<Turbulence> {
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength ScaleX { get; init; } = ShortSideLength.Of(960d, PixelExtent.Reference);
    public ShortSideLength ScaleY { get; init; } = ShortSideLength.Of(960d, PixelExtent.Reference);
    public Vector2 Amount { get; init; } = Vector2.Zero;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Turbulence Default { get; } = new();

    private bool Still => Amount == Vector2.Zero;

    public EffectNeeds Needs
        => this switch { { Still: true } or { Rate: 0f } => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Still switch {
            true => Option<PixelPass>.None,
            false => Some(Resampling.Displaced(
                input,
                new Displacement.Turbulence(
                    new NoiseSource(Basis, ScaleX, ScaleY, DriftX: 0f, DriftY: 0f, Evolution: Rate),
                    Amount,
                    Hold.Held(Clock.At(context)).TotalSeconds,
                    HashSeed.Of(NoiseStream.Turbulence, Seed)),
                UnitPoint.Center.Vector)),
        };
}
