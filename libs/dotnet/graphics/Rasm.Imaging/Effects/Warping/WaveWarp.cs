using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WaveWarp([property: Range(1, int.MaxValue)] int Count = 5, float MinAmplitude = 5f / 35f, float MaxAmplitude = 1f, float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp> {
    public WaveFront Front { get; init; } = WaveFront.Linear;
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Of(10d, PixelExtent.Reference);
    public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Of(120d, PixelExtent.Reference);
    public Vector2 Amount { get; init; } = Vector2.Zero;
    public Angle Direction { get; init; } = Angle.Zero;
    public Angle Spread { get; init; } = Angle.Zero;
    public Angle Phase { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static WaveWarp Default { get; } = new();

    private bool Still => Amount == Vector2.Zero || this is { MinAmplitude: 0f, MaxAmplitude: 0f };

    public EffectNeeds Needs
        => this switch { { Still: true } or { Rate: 0f } => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Still switch {
            true => Option<PixelPass>.None,
            false => Displacement.Wave.Validated(
                    Profile,
                    Count,
                    (MinWavelength, MaxWavelength),
                    (MinAmplitude, MaxAmplitude),
                    Amount,
                    (float)Direction.Radians,
                    (float)Spread.Radians,
                    (float)Phase.Revolutions - Rate * (float)Hold.Held(Clock.At(context)).TotalSeconds,
                    Front.Ring.Map(turn => (turn, Radius)),
                    HashSeed.Of(NoiseStream.WaveWarp, Seed))
                .Map(waves => Some(Resampling.Displaced(input, waves, Center))),
        };
}

[SmartEnum<string>]
public sealed partial class WaveFront {
    public static readonly WaveFront Linear = new("linear", None);
    public static readonly WaveFront Radial = new("radial", Some(Angle.Zero));
    public static readonly WaveFront Zigzag = new("zigzag", Some(Angle.FromDegrees(90)));
    public static readonly WaveFront Pond = new("pond", Some(Angle.FromDegrees(45)));

    public Option<Angle> Ring { get; }
}
