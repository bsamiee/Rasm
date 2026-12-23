using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Starfield : IEffect<Starfield>, IDomains<Starfield> {
    public static Seq<DomainRule<Starfield>> Domains { get; } = [
        DomainRule.Of(static (Starfield state) => state.StarExposure, static _ => Scale.Free with { Usual = Some((-3d, 3d)) }),
    ];

    private static readonly Coverage s_band = new(
        new CoverageSource.Shape(
            ShapePrimitive.Default with {
                Kind = ShapeKind.Box,
                Width = ShortSideLength.Create(2f),
                Height = ShortSideLength.Create(0.36f),
                Placement = new FieldPlacement(UnitPoint.Center, Angle.FromDegrees(-24)),
            },
            ShortSideLength.Create(0.36f)),
        new CoverageLayer(new CoverageSource.Clouds(NoiseSource.Default with {
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(6f, 0.65f, 2f), 0.4f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(0.4f),
            ScaleY = ShortSideLength.Create(0.4f),
        })) {
            Response = ToneCurve.Validated([
                new UnitPoint(Fraction.Clamped(0.3f), Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.Clamped(0.4f)),
                new UnitPoint(Fraction.Clamped(0.7f), Fraction.MaxValue),
            ]).ThrowIfFail(),
        });

    public static Starfield Default { get; } = new();

    public static Starfield MilkyWay { get; } = Default with {
        Stars = Default.Stars with { Spacing = ShortSideLength.Create(1f / 190f), Density = new Varying<float>(1f) { Follows = s_band, Least = 0.12f } },
        NebulaDensity = 0.9f,
        NebulaExposure = -3.3f,
        Dust = 1.5f,
        SkyExposure = -7f,
    };

    public static Starfield Cluster { get; } = Default with {
        Stars = Default.Stars with { Density = new Varying<float>(1f) { Follows = Coverage.Clusters, Least = 0.05f } },
        SkyExposure = -7f,
    };

    public static Starfield Flythrough { get; } = Default with {
        Stars = Default.Stars with { Spacing = ShortSideLength.Create(1f / 24f), Density = 0.6f, Brightness = -4f, Levels = 24, Rise = 2f, Growth = 0.15f },
        Flight = 6f,
        SkyExposure = -8f,
    };

    [Description("Places, sizes, and light of the stars, each level brighter and rarer than the one before it")]
    public Scatter Stars { get; init; } = new(ShortSideLength.Create(1f / 130f), ShortSideLength.Create(0.0009f)) {
        Brightness = -5.8f,
        Levels = 8,
        Rise = 4f / 3f,
        Growth = 0.12f,
    };

    [Description("Exposure adjustment in stops for the stars alone")]
    public float StarExposure { get; init; }

    [Description("Stops of light the sky behind the stars keeps, and 0 adds stars to it as it is")]
    [Range(-16d, 0d)]
    public float SkyExposure { get; init; }

    [Description("Coolest and hottest stars")]
    public Blackbody Spectrum { get; init; } = new(UnitsNet.Temperature.FromKelvins(3200d), UnitsNet.Temperature.FromKelvins(11_000d));

    [Description("Share of stars warmer than the middle of the two temperatures")]
    [Range(0d, 1d)]
    public float Warm { get; init; } = 0.25f;

    [Description("Colors stars take in place of their temperature")]
    public Option<ColorRamp> StarColors { get; init; }

    [Description("Light of the glow around a star as a share of its core")]
    public float Halo { get; init; } = 0.02f;

    [Description("Light of the spikes of a star as a share of its core")]
    public float Spikes { get; init; }

    [Description("Spikes of each star")]
    [Range(2, 16)]
    public int Points { get; init; } = 4;

    [Description("Stops the light of a star swings by as it twinkles")]
    public float Twinkle { get; init; }

    [Description("Swings of a twinkling star each second")]
    public float TwinkleRate { get; init; } = 3f;

    public Angle Heading { get; init; }

    [Description("Short sides the brightest stars drift each second")]
    public float Speed { get; init; }

    [Description("Doublings of drift across one level, so fainter stars pass slower")]
    public float Parallax { get; init; } = 0.5f;

    [Description("Levels the view flies past each second, away from the center, each level one distance nearer than the one before it")]
    public float Flight { get; init; }

    [Description("Time the shutter stays open, drawing moving stars as streaks")]
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(1d / 48d);

    public NoiseSource Nebula { get; init; } = NoiseSource.Default with {
        Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(6f, 0.56f, 2f), 0.6f).ThrowIfFail(),
        ScaleX = ShortSideLength.Create(1f / 3f),
        ScaleY = ShortSideLength.Create(1f / 3f),
    };

    public ColorRamp NebulaColors { get; init; } = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 0.45d, 0.6d, 1d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.8d, 0.6d));

    [Description("Share of the sky its clouds of light fill")]
    [Range(0d, 1d)]
    public float NebulaDensity { get; init; } = 0.5f;

    [Description("Stops of light the clouds give off, and none leaves them out")]
    public Option<float> NebulaExposure { get; init; }

    [Description("Depth of the dark lanes, which dim and redden the light behind them")]
    public float Dust { get; init; }

    public Option<NoiseSource> DustNoise { get; init; }
    public Option<Coverage> NebulaCoverage { get; init; }
    public Option<Coverage> DustCoverage { get; init; }
    public Vector2 DustBand { get; init; } = new(0.42f, 0.68f);
    public Vector3 Extinction { get; init; } = new(0.8f, 1f, 1.3f);
    public float NebulaPower { get; init; } = 2f;
    [Range(0f, 1f)] public float NebulaAlignment { get; init; } = 1f;
    [Range(0f, 1f)] public float DustAlignment { get; init; } = 1f;
    public Option<float> PlacementJitter { get; init; }
    public float SizeVariationStops { get; init; }
    public float BrightnessVariationStops { get; init; }
    public Angle SpikeRotation { get; init; }
    public float SpikeWidth { get; init; } = 1f;

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Glowing => NebulaExposure.IsSome && NebulaDensity > 0f;
    public bool UsesNebulaNoise => Glowing || (Dust > 0f && DustNoise.IsNone);
    private Option<Coverage> EmissionMask => Glowing ? NebulaCoverage : default;
    private Option<Coverage> AbsorptionMask => Dust > 0f && (Glowing || !Stars.IsEmpty) ? DustCoverage : default;

    private bool Dark => Stars.IsEmpty && !Glowing && SkyExposure is 0f;

    public EffectNeeds Needs
        => Dark ? EffectNeeds.None
            : Stars.Needs + EmissionMask.Map(static mask => mask.Needs).IfNone(EffectNeeds.None) + AbsorptionMask.Map(static mask => mask.Needs).IfNone(EffectNeeds.None)
              + ((!Stars.IsEmpty && (Twinkle * TwinkleRate is not 0f || Speed is not 0f || Flight is not 0f || Stars.Life.Exists(static life => life > NodaTime.Duration.Zero)))
                  || (Glowing && Nebula.Animated) || (Dust > 0f && DustNoise.IfNone(Nebula).Animated) ? Clock.Needs : EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Dark ? Option<EffectResult>.None
            : from colors in StarColors.Match(Some: context.Ramp, None: () => Spectrum.Glow(context.Working, Warm))
              from _ in UsesNebulaNoise ? Nebula.Validated() : Nebula
              from dust in (Dust > 0f ? DustNoise : default).Traverse(static source => source.Validated()).As()
              from nebulaMask in EmissionMask.Traverse(coverage => coverage.Plane(input, context)).As()
              from dustMask in AbsorptionMask.Traverse(coverage => coverage.Plane(input, context)).As()
              from clouds in context.Ramp(NebulaColors)
              let time = Clock.At(context).Held
              let stars = StarExposure is 0f ? Stars : Stars with { Brightness = Stars.Brightness.Map(stops => stops + StarExposure) }
              from placed in context.Scattered(input, stars, NoiseSequence.Starfield, time, reach: 0f)
              let heading = double.SinCos(Heading.Radians)
              let velocity = Speed * float.Exp2(Parallax * (1 - Stars.Levels)) * new Vector2((float)heading.Cos, (float)heading.Sin)
              let field = new ProceduralField.Starfield(
                  this, placed with { Travel = velocity * (float)time.TotalSeconds, Parallax = Parallax, Zoom = Flight * (float)time.TotalSeconds, Flying = Flight is not 0f },
                  colors, velocity * (float)Shutter.TotalSeconds, Flight * (float)Shutter.TotalSeconds, clouds, nebulaMask.Flatten(), dustMask.Flatten(),
                  context.Encoding, Placement.Frame(context.Extent), Placement.Shares(context.Extent))
              select Some(SkyExposure is 0f ? context.Light(field) : context.Layer(field));
}
