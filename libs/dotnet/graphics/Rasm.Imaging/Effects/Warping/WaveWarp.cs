using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveWarp([property: Range(1, int.MaxValue)] int Count = 5, float MinAmplitude = 1f / 7f, float MaxAmplitude = 1f, float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp>, IDomains<WaveWarp> {
    public static Seq<DomainRule<WaveWarp>> Domains { get; } = [
        DomainRule.Of(static (WaveWarp state) => state.MaxAmplitude, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    [Description("Exponential decay per short side from the center of the waves")]
    [Range(0f, float.MaxValue)]
    public float Decay { get; init; }

    public WaveFront Front { get; init; } = WaveFront.Linear;
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));
    public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(120d));
    public Vector2 Amount { get; init; } = new(0.006f);
    public Angle Direction { get; init; } = Angle.Zero;
    public Angle Spread { get; init; } = Angle.Zero;
    public Angle Phase { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static WaveWarp Default { get; } = new();

    private bool Still => Amount == Vector2.Zero || this is { MinAmplitude: 0f, MaxAmplitude: 0f };

    public EffectNeeds Needs => Still || Rate is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Still switch {
            true => Option<EffectResult>.None,
            false => Displacement.Wave.Validated(
                    Profile,
                    Count,
                    (MinWavelength, MaxWavelength),
                    (MinAmplitude, MaxAmplitude),
                    Amount,
                    (float)Direction.Radians,
                    (float)Spread.Radians,
                    (float)Phase.Revolutions - Rate * (float)Clock.At(context).Held.TotalSeconds,
                    Front.Ring.Map(turn => (turn, Radius)),
                    HashSeed.Of(NoiseSequence.WaveWarp, Seed), Decay)
                .Map(waves => Some(Resampling.Displaced(waves, Center))),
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
