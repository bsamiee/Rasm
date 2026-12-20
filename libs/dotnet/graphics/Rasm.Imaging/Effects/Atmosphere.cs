using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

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
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.65f, 2f), 0.4f, Fractal.Fbm, 0f, 1f)),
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
        Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.56f, 2f), 0.6f, Fractal.Fbm, 0f, 1f)),
        ScaleX = ShortSideLength.Create(1f / 3f),
        ScaleY = ShortSideLength.Create(1f / 3f),
    };

    public ColorRamp NebulaColors { get; init; } = Ramps.Sampled(
        static position => new Unicolour(ColourSpace.RgbLinear, 0.45d, 0.6d, 1d).Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.8d, 0.6d), ColourSpace.RgbLinear, position),
        0f, 1f);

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

    internal EffectNeeds CoverageNeeds => Stars.Needs + EmissionMask.Map(static mask => mask.Needs).IfNone(EffectNeeds.None)
        + AbsorptionMask.Map(static mask => mask.Needs).IfNone(EffectNeeds.None);

    public EffectNeeds Needs
        => (!Stars.IsEmpty && (Twinkle * TwinkleRate is not 0f || Speed is not 0f || Flight is not 0f || Stars.Life.Exists(static life => life > NodaTime.Duration.Zero)))
            || (Glowing && Nebula.Animated) || (Dust > 0f && DustNoise.IfNone(Nebula).Animated)
            ? Clock.Needs
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Stars.IsEmpty && !Glowing && SkyExposure is 0f ? Option<EffectResult>.None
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
              select Some(context.Layer(new ProceduralField.Starfield(
                  this, placed with { Travel = velocity * (float)time.TotalSeconds, Parallax = Parallax, Zoom = Flight * (float)time.TotalSeconds, Flying = Flight is not 0f },
                  colors, velocity * (float)Shutter.TotalSeconds, Flight * (float)Shutter.TotalSeconds, clouds, nebulaMask.Flatten(), dustMask.Flatten(),
                  context.Encoding, Placement.Frame(context.Extent), Placement.Shares(context.Extent))));
}

public closed record Fog : IEffect<Fog> {
    public sealed record Veil : Fog {
        public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0.84d, 0.89d, 0.96d);
    }

    public sealed record Depth(float Variation = 0f, int Seed = 0) : Fog, IDomains<Depth> {
        public static Seq<DomainRule<Depth>> Domains { get; } = [
            DomainRule.Of(static (Depth state) => state.Density.Value, static _ => Scale.Free.Within(0d, 20d) with { Usual = Some((0d, 3d)) }),
        ];

        [Range(0d, 20d)] public Varying<float> Density { get; init; } = 1f;
        [Description("Distance where fog begins")] public UnitsNet.Length Start { get; init; }
        [Description("Distance beyond the start where five percent of contrast remains at unit density")]
        public UnitsNet.Length Visibility { get; init; } = UnitsNet.Length.FromMeters(300);
        [Description("Rise above the camera that reduces density by a factor of e")]
        public Option<UnitsNet.Length> ScaleHeight { get; init; }
        [Description("Direction toward the sun in world space")]
        public Vector3 Sun { get; init; } = Vector3.UnitZ;
        [Range(0d, double.PositiveInfinity)] public float SunGlow { get; init; }
        [Range(-0.99d, 0.99d)] public float Forward { get; init; } = 0.76f;
        internal double AttenuationLength => Visibility.Meters.ToDouble() / double.Log(20d);
        [Description("Distance past which fog stops")] public Option<UnitsNet.Length> Cutoff { get; init; }
        public NoiseSource Noise { get; init; } =
            NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(4f, 0.2f, 2f), 0f, Fractal.Fbm, 0f, 1f)) };
        public ColorRamp Colors { get; init; } = Ramps.Solid(new Veil().Color);
        public EffectClock Clock { get; init; } = EffectClock.Default;

        public Fin<Depth> HalfGone(UnitsNet.Length distance)
            => from valid in Fault.Unless(distance > Start && Visibility > UnitsNet.Length.Zero && Cutoff.ForAll(end => distance <= end), ImagingReason.Range, distance)
               from reachable in Fault.Unless(Amount is > 0.5f and <= 1f, ImagingReason.Range, Amount)
               let density = -double.Log(1d - 0.5d / Amount) * AttenuationLength / (distance - Start).Meters.ToDouble()
               from calibrated in Property.Of(static (Depth fog) => fog.Density.Value).Written(this, (float)density)
               select calibrated;
    }

    public static Fog Default { get; } = new Depth { Start = UnitsNet.Length.FromMeters(4), Visibility = UnitsNet.Length.FromMeters(85), Amount = 0.7f };
    public static EffectLook<Fog> GroundFog { get; } = new(nameof(GroundFog), new Veil { Amount = 0.48f }) {
        Where = new Coverage(new CoverageLayer(CoverageSource.Elevation.Default) { Inverted = true }, CoverageSource.Clouds.Default),
    };
    public static Fog Haze { get; } = new Veil {
        Color = new(ColourSpace.RgbLinear, Metering.MiddleGray),
        Amount = 0.35f,
        Diffusion = ShortSideLength.Create(PixelExtent.Reference.Across(0.75f)),
    };

    [Range(0d, 1d)] public float Amount { get; init; } = 1f;
    public Option<ShortSideLength> Diffusion { get; init; }

    private bool Clear => Amount is 0f || this is Depth { Density.Value: 0f };

    public EffectNeeds Needs
        => this is Depth depth && !Clear
            ? new EffectNeeds { Guides = [GuideRole.Depth], Time = depth.Variation is not 0f && depth.Noise.Animated && depth.Clock.Needs.Time }
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            { Clear: true } => Option<PixelPass>.None,
            Veil { Color: var color } => context.Associated([context.Working.Linear(color) with { W = Amount }])
                .Map(texel => Some<PixelPass>(new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)))),
            Depth depth =>
                from valid in Fault.Unless(depth.Visibility > UnitsNet.Length.Zero && depth.Density.Value is >= 0f and <= 20f,
                    ImagingReason.Range, (depth.Visibility, depth.Density.Value))
                from height in Fault.Unless(depth.ScaleHeight.ForAll(static value => value > UnitsNet.Length.Zero), ImagingReason.Range, depth.ScaleHeight)
                from sky in Fault.Unless(depth.SunGlow >= 0f && depth.Forward is > -1f and < 1f && (depth.SunGlow is 0f || depth.Sun.LengthSquared() > 0f),
                    ImagingReason.Range, (depth.SunGlow, depth.Forward, depth.Sun))
                from camera in context.View
                from guide in context.Required(GuideRole.Depth)
                from noise in depth.Variation is 0f ? depth.Noise : depth.Noise.Validated()
                from density in context.Varied(input, depth.Density)
                from ramp in context.Ramp(depth.Colors)
                from colors in Amount is 1f ? ramp : RampTable.From(ramp.Sampling, [.. ramp.Samples.Select(sample => sample with { W = sample.W * Amount })])
                let view = camera.WorldToView
                let extinction = new Extinction((float)depth.Start.Meters, (float)depth.AttenuationLength, depth.Cutoff.Map(static cutoff => (float)cutoff.Meters))
                select Some(context.Field(new ProceduralField.Fog(
                    camera.Lens, guide, colors, context.Encoding, noise, depth.Variation, depth.Clock.At(context).Held.TotalSeconds,
                    FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.Fog, depth.Seed), extinction, density,
                    depth.ScaleHeight.Map(static value => 1f / (float)value.Meters).IfNone(0f), Vector3.TransformNormal(Vector3.UnitZ, view),
                    depth.SunGlow is 0f ? Vector3.Zero : Vector3.Normalize(Vector3.TransformNormal(depth.Sun, view)), depth.SunGlow, depth.Forward))),
        }).Map(layer => layer.Map(EffectResult (held) => new EffectResult.Layer(context.Diffused(held, input, Diffusion))));
}

public sealed record NoiseTexture(float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture>, IDomains<NoiseTexture> {
    public static Seq<DomainRule<NoiseTexture>> Domains { get; } = [
        DomainRule.Of(static (NoiseTexture state) => state.Warp, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    private static readonly WaveNoise s_wave = NoiseBasis.Wave.Default.Noise;
    private static readonly NoiseBasis s_shimmer =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.5f, 2.1f), 0f, Fractal.Fbm, 0f, 1f));

    public static NoiseTexture Default { get; } = new();

    public static NoiseTexture TurbulentNoise { get; } = Default with { Noise = Default.Noise with { Evolution = 0.3f } };

    public static NoiseTexture BlockNoise { get; } = Default with { Noise = Default.Noise with { Basis = NoiseBasis.White.Default } };

    public static NoiseTexture Diamonds { get; } = Default with {
        Noise = Default.Noise with {
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F2, 2f, 0f, 0f)),
        },
    };

    public static NoiseTexture VoronoiNoise { get; } = TurbulentNoise with {
        Noise = TurbulentNoise.Noise with {
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(1f, 0.5f, 2f), VoronoiFeature.F1, 2f, 1f, 0f)),
        },
    };

    public static NoiseTexture VoronoiCells { get; } = Default with {
        Noise = Default.Noise with {
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.DistanceToEdge, 2f, 1f, 0f)),
            DriftY = -0.6f,
        },
    };

    public static NoiseTexture Waves { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Wave(WaveNoise.Create(s_wave.Dimensions, s_wave.Octaves, 4f, s_wave.WaveType, s_wave.Profile, s_wave.Phase, 2f)),
            ScaleX = ShortSideLength.Create(float.Tau / 20f),
            ScaleY = ShortSideLength.Create(float.Tau / 20f),
            DriftX = -0.3f / 20f,
        },
    };

    public static NoiseTexture Shards { get; } = VoronoiNoise with {
        Noise = VoronoiNoise.Noise with {
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(2.56f, 0.165441f, 2.6f), VoronoiFeature.F1, 0.4f, 1f, 1f)),
            ScaleX = ShortSideLength.Create(0.075f),
            ScaleY = ShortSideLength.Create(0.075f),
        },
    };

    public static EffectLook<NoiseTexture> LightLeak { get; } = new(nameof(LightLeak), Default with {
        Noise = NoiseSource.Default with {
            Basis = NoiseBasis.Perlin.Plain,
            ScaleX = ShortSideLength.Create(1f / 0.7f),
            ScaleY = ShortSideLength.Create(1f / 0.7f),
            Evolution = 0.5f,
        },
        Leaks = new Scatter(ShortSideLength.Create(0.34f), ShortSideLength.Create(0.26f)) { Density = 0.55f, Brightness = 0.6f, Growth = 0.75f },
        Drift = 0.1f,
        Colors = Ramps.Sampled(
            static position => position < 0.45f
                ? new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.26d).Mix(
                    new Unicolour(ColourSpace.RgbLinear, 1d, 0.16d, 0.025d), ColourSpace.RgbLinear, position / 0.45f)
                : new Unicolour(ColourSpace.RgbLinear, 1d, 0.16d, 0.025d).Mix(
                    new Unicolour(ColourSpace.RgbLinear, 0.48d, 0.015d, 0.008d), ColourSpace.RgbLinear, (position - 0.45f) / 0.55f),
            0f, 0.45f, 1f),
    });

    public static EffectLook<NoiseTexture> Flow { get; } = new(nameof(Flow), Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(2.48f, 0f, 12.4f), 7.25f, Fractal.Fbm, 0f, 1f)),
            Evolution = 0.15f,
        },
        Warp = 0.0566f,
        Colors = Ramps.Sampled(
            static position => new Unicolour(
                ColourSpace.RgbLinear,
                new Unicolour(ColourSpace.RgbLinear, 0.305d, 0.129d, 1d)
                    .Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.059d, 0.298d), ColourSpace.RgbLinear,
                        Polynomial.Evaluate(Ramps.Share(position, 0.62f, 1.1f), [0d, 0d, 0d, 10d, -15d, 6d])).RgbLinear.Tuple,
                Ramps.Share(position, 0.37f, 0.87f)),
            0.37f, 0.62f, 0.87f, 1f),
    }) { Blend = BlendingMode.Add };

    public static NoiseTexture Vortex { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(4f, 0.2f, 3f), 0.5f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(1f / 6f),
            ScaleY = ShortSideLength.Create(1f / 6f),
            Evolution = 0.3f,
        },
        VortexShape = VortexField.Default,
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.04d, 0.59d, 0.8d), Fraction.Clamped(0.34f), Fraction.MaxValue, eased: true),
        Extinction = 0.7f,
    };

    public static NoiseTexture Fire { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(5f, 0.55f, 2.1f), 0.7f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.055f),
            ScaleY = ShortSideLength.Create(0.105f),
            DriftY = 0.36f,
            Evolution = 0.65f,
        },
        Warp = 0.11f,
        WarpBasis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.55f, 2f), 0.3f, Fractal.Fbm, 0f, 1f)),
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 1d), Fraction.Clamped(0.075f), Fraction.MaxValue),
        Flame = new FieldEnvelope(ShortSideLength.Create(0.42f), ShortSideLength.Create(0.68f)),
        Sparks = new Scatter(ShortSideLength.Create(0.032f), ShortSideLength.Create(0.0018f)) {
            Density = 0.16f, Brightness = 1.5f, Growth = 0.75f, Life = NodaTime.Duration.FromSeconds(1.1d), Onset = 0.08f,
        },
        Lean = 0.06f,
        Flicker = 0.55f,
        Shadow = 0.65f,
        Contrast = 2.4f,
        Extinction = 3.5f,
        Cooling = 0.5f,
        Incandescence = new Blackbody(UnitsNet.Temperature.FromKelvins(1050), UnitsNet.Temperature.FromKelvins(3200)),
    };

    public static NoiseTexture Smoke { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(5f, 0.55f, 2f), 0.5f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.2f)),
            ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(1.5f * 0.2f)),
            DriftY = ShortSideLength.Create(PixelExtent.Reference.Across(0.05f)),
            Evolution = 0.3f,
        },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.04d), Fraction.Clamped(0.4f), Fraction.Clamped(0.8f), eased: true),
        Extinction = 1.25f,
        Shadow = 0.5f,
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        SourceHeight = ShortSideLength.Create(0.9f),
    };

    public static NoiseTexture Mist { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(5f, 0.52f, 2.05f), 0.15f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.6f)),
            ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(0.19f)),
            DriftX = ShortSideLength.Create(PixelExtent.Reference.Across(0.025f)),
            Evolution = 0.12f,
        },
        Warp = 0.05f,
        WarpBasis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.5f, 2f), 0f, Fractal.Fbm, 0f, 1f)),
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.88d, 0.92d, 0.97d), Fraction.Clamped(0.28f), Fraction.Clamped(0.88f), eased: true),
        Extinction = 0.68f,
        Shadow = 0.32f,
        Contrast = 1.2f,
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        SourceHeight = ShortSideLength.Create(0.62f),
    };

    public NoiseSource Noise { get; init; } = NoiseSource.Default with { ScaleX = ShortSideLength.Create(1f / 5f), ScaleY = ShortSideLength.Create(1f / 5f) };
    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public NoiseBasis WarpBasis { get; init; } =
        new NoiseBasis.Wave(WaveNoise.Create(NoiseDimensions.Three, Octaves.Create(2f, 0.186957f, 2f), 14.9f, WaveType.Bands, WaveProfile.Sine, Angle.FromRadians(-3), 1.3f));
    public ColorRamp Colors { get; init; } = Ramps.Sampled(
        static value => new Unicolour(ColourSpace.RgbLinear, value, value, value, 0.5d * value * value), 0f, 0.5f, 1f);
    [Range(0d, double.PositiveInfinity)] public float Contrast { get; init; } = 1f;
    [Description("Width at the base and height of the flame")] public Option<FieldEnvelope> Flame { get; init; }
    [Description("Horizontal displacement per unit of rise")] public float Lean { get; init; }
    public float Flicker { get; init; }
    public Option<Scatter> Sparks { get; init; }
    [Description("Light along the film edges, with each radius setting its reach into the frame")]
    public Option<Scatter> Leaks { get; init; }
    [Description("Short sides the leaks drift each second")] public float Drift { get; init; }
    public Angle Lighting { get; init; } = Angle.FromDegrees(135);
    [Description("Shadow depth in stops")] public float Shadow { get; init; }
    [Description("Height over which the cloud thins to clear")] public Option<ShortSideLength> SourceHeight { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<VortexField> VortexShape { get; init; }
    public Option<FieldEnvelope> Envelope { get; init; }
    public Option<Blackbody> Incandescence { get; init; }
    [Description("Light lost as the flame cools, from constant brightness to the fourth power of absolute temperature")]
    [Range(0d, 1d)]
    public float Cooling { get; init; }
    public Option<float> Extinction { get; init; }

    public EffectNeeds Needs
        => Noise.Animated || VortexShape.Exists(static shape => shape.Spin is not 0f) || Sparks.IsSome
            || Leaks.Exists(scatter => Drift is not 0f || scatter.Life.IsSome)
            ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from noise in Noise.Validated()
           from vortex in Fault.Unless(!VortexShape.Exists(static shape => (float)shape.Radius is 0f), ImagingReason.Range, VortexShape)
           from valid in Fault.Unless(
               Flame.ForAll(static shape => shape.Width > 0f && shape.Height > 0f) && Contrast is >= 0f and < float.PositiveInfinity
               && Extinction.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
               && Cooling is >= 0f and <= 1f && float.IsFinite(Warp) && float.IsFinite(Lean) && float.IsFinite(Flicker) && float.IsFinite(Shadow),
               ImagingReason.Range, (Flame, Contrast, Extinction, Cooling, Warp, Lean, Flicker, Shadow))
           from colors in context.Ramp(Colors)
           let time = Clock.At(context).Held
           from sparks in Sparks.Traverse(scatter => context.Scattered(input, scatter, NoiseSequence.NoiseTexture, time, period: 1u)).As()
           from leaks in Leaks.Traverse(scatter => context.Scattered(input, scatter, NoiseSequence.NoiseTexture, time, period: 2u)).As()
           from incandescence in Incandescence.Traverse(emission => emission.Glow(context.Working, radiance: 4f * Cooling)).As()
           let frame = Placement.Frame(context.Extent)
           let lighting = double.SinCos(Lighting.Radians)
           let field = new ProceduralField.NoiseLayer(
               noise, WarpBasis, Warp, time.TotalSeconds, frame, HashSeed.Of(NoiseSequence.NoiseTexture, Seed), colors,
               incandescence, context.Encoding,
               VortexShape, Envelope, Extinction, Contrast, Flame, Lean, Flicker,
               new Vector2((float)lighting.Cos * noise.ScaleX, (float)lighting.Sin * noise.ScaleY), Shadow, SourceHeight.Share, Placement.Shares(context.Extent),
               sparks.Map(placed => placed with { Travel = new Vector2(noise.DriftX, noise.DriftY) * (float)time.TotalSeconds }),
               leaks.Map(placed => placed with { Travel = new Vector2(Drift * (float)time.TotalSeconds) }))
           from shimmer in Flame.Traverse(flame =>
               from scaleX in ShortSideLength.Of(double.Max(0.032d, 0.14d * flame.Width) * context.Extent.ShortSide, context.Extent)
               from scaleY in ShortSideLength.Of(double.Max(0.06d, 0.24d * flame.Height) * context.Extent.ShortSide, context.Extent)
               let feather = float.Max(0.32f * flame.Width, 1f / context.Extent.ShortSide)
               let plume = new DistanceField.Inverted(new DistanceField.Capsule(
                   new Vector2(0f, 0.24f * flame.Height), new Vector2(Lean * 1.45f * flame.Height, 1.45f * flame.Height), 0.36f * flame.Width, 0.72f * flame.Width))
               let heat = context.Field(new ProceduralField.Focus(plume, frame, feather, Power: 2, Cap: 1f))
               let air = new NoiseSource(s_shimmer, scaleX, scaleY, noise.DriftX, noise.DriftY + 0.45f, noise.Evolution + 0.55f)
               select new PixelPass.Warped(input, [new WarpSample(new CoordinateMap.Displacement(
                   new Displacement.Turbulence(air, new Vector2(0.006f, 0.0026f), time.TotalSeconds, HashSeed.Of(NoiseSequence.Turbulence, Seed)),
                   UnitPoint.Center.Vector, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)]) { Share = new VaryingNumber(1f, Coverage: Some(heat)) }).As()
           select Some(shimmer.Match(
               Some: backdrop => new EffectResult.Layer(context.Field(field)) { Backdrop = Some<PixelPass>(backdrop) },
               None: () => context.Layer(field)));
}

public sealed record ParticleField(
    float Evolution = 0.16f, float Depth = 6f, float DepthVariation = 1f, float Focus = 0.5f, float Fringe = 0f, float Fade = 0f, bool Covering = true,
    float Incandescence = 0f, float Twinkle = 0.4f, float TwinkleRate = 1.5f) : IEffect<ParticleField>, IDomains<ParticleField> {
    public static Seq<DomainRule<ParticleField>> Domains { get; } = [
        DomainRule.Of(static (ParticleField state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    private static readonly ColorRamp s_snow = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.86d, 0.92d, 1d, 0.42d));
    private static readonly ColorRamp s_dustColors = Ramps.Sampled(
        static at => new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.28d).Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.90d, 0.62d), ColourSpace.RgbLinear, at),
        0f, 1f);
    private static readonly ColorRamp s_dustCoating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.035d, 0.028d, 0.022d, 0.82d));
    private static readonly Speed s_rainfall = Speed.FromMillimetersPerHour(8);
    private static readonly double s_diameter = MeanDiameter(s_rainfall);
    private static readonly UnitsNet.Length s_framing = UnitsNet.Length.FromMeters(0.75d);
    private static readonly Iris s_round = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);

    public static ParticleField Default { get; } = new();

    public static ParticleField Rain { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.048f), ShortSideLength.Create((float)(s_diameter / (2d * s_framing.Millimeters.ToDouble())))) {
            Density = 0.3f, Brightness = 1.5f, Levels = 4, Growth = 0.5f,
        },
        Depth = 3.2f,
        Focus = 0.72f,
        Fade = 0.45f,
        Covering = false,
        Twinkle = 0f,
        Softness = 0.38f,
        Rainfall = s_rainfall,
        FallSpeed = Speed.FromMetersPerSecond(9),
        Crosswind = Speed.FromMetersPerSecond(1.8d),
        Gusts = 0.05f,
        Turbulence = None,
        Defocus = ShortSideLength.Create(0.004f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 120d),
        Colors = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.86d, 0.92d, 1d)),
        Coating = Ramps.White,
        Radiance = 2.6f,
    };

    public static ParticleField Snow { get; } = Rain with {
        Elements = new Scatter(ShortSideLength.Create(0.075f), ShortSideLength.Create(0.0024f)) { Density = 0.28f, Levels = 4, Growth = 1.15f },
        Depth = 4.2f,
        Focus = 0.65f,
        Fade = 0f,
        Softness = 0.72f,
        Rainfall = None,
        Gusts = 0.2f,
        FallSpeed = Speed.FromMetersPerSecond(1),
        Crosswind = Speed.FromMetersPerSecond(0.28d),
        FrameHeight = UnitsNet.Length.FromMeters(2.25d),
        Shutter = NodaTime.Duration.FromSeconds(1d / 60d),
        Turbulence = ShortSideLength.Create(0.022f),
        Eddy = ShortSideLength.Create(0.16f),
        Defocus = ShortSideLength.Create(0.011f),
        Covering = true,
        Colors = s_snow,
        Coating = s_snow,
        Radiance = -1.2f,
        Haze = 0.015f,
    };

    public static ParticleField Sparks { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.048f), ShortSideLength.Create(0.0022f)) {
            Density = 0.74f,
            Brightness = 0.85f,
            Levels = 3,
            Growth = 0.85f,
            Rise = 1.2f,
            Life = NodaTime.Duration.FromSeconds(1.8d),
            Onset = 0.05f,
        },
        Depth = 4.5f,
        Fade = 1f,
        Covering = true,
        Incandescence = 1f,
        Aperture = Iris.Create(6, double.Pi / 3d, 0.5d, 0d, 1d),
        Twinkle = 0.3f,
        TwinkleRate = 6f,
        Softness = 0.55f,
        Heading = Angle.FromDegrees(84),
        ScreenSpeed = 1.05f,
        Gravity = Acceleration.FromMetersPerSecondSquared(1.05d),
        Emitter = new UnitPoint(Fraction.Clamped(0.67f), Fraction.Clamped(0.8f)),
        EmitterRadius = ShortSideLength.Create(0.145f),
        Launch = Angle.FromDegrees(95),
        Turbulence = ShortSideLength.Create(0.03f),
        Eddy = ShortSideLength.Create(0.12f),
        Defocus = ShortSideLength.Create(0.0022f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 18d),
        Coating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.018d, 0.013d, 0.01d, 0.98d)),
        Emission = new(UnitsNet.Temperature.FromKelvins(1100d), UnitsNet.Temperature.FromKelvins(3500d)),
        Cooling = 1f,
        Radiance = 4.4f,
    };

    public static ParticleField Embers { get; } = Sparks with {
        Elements = new Scatter(ShortSideLength.Create(0.072f), ShortSideLength.Create(0.0025f)) {
            Evenness = 0.2f,
            Density = 0.2f,
            Brightness = 0.5f,
            Levels = 4,
            Growth = 0.72f,
            Rise = 0.9f,
            Life = NodaTime.Duration.FromSeconds(2.4d),
            Onset = 0.12f,
        },
        Emitter = None,
        Gravity = Acceleration.Zero,
        ScreenSpeed = 0.16f,
        Heading = Angle.FromDegrees(78),
        Launch = Angle.Zero,
        Turbulence = ShortSideLength.Create(0.042f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 24d),
        Emission = new(UnitsNet.Temperature.FromKelvins(1000d), UnitsNet.Temperature.FromKelvins(2650d)),
        Radiance = 3.8f,
    };

    public static EffectLook<ParticleField> CellRain { get; } = new(nameof(CellRain), Default with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(0.05f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.005f))) {
            Density = 1f, Levels = 4,
        },
        Depth = 4f,
        Focus = 1f,
        Twinkle = 0f,
        Covering = true,
        Colors = Ramps.White,
        Coating = Ramps.White,
        Radiance = None,
        Softness = 0f,
        Heading = Angle.FromDegrees(-90),
        ScreenSpeed = 24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * PixelExtent.Reference.Across(1f / 2f),
        Turbulence = ShortSideLength.Create(PixelExtent.Reference.Across(0.12f / 2f / 2f)),
        Eddy = ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 1.6f)),
        Defocus = None,
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
    }) { Exposure = 2f, Blend = BlendingMode.Add };

    public static ParticleField Starfield { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.028f), ShortSideLength.Create(0.0007f)) { Density = 0.22f, Brightness = -3.4f, Levels = 5, Growth = 0.38f, Rise = 2.4f },
        Depth = 1f,
        Covering = false,
        Colors = Ramps.White,
        Coating = Ramps.White,
        Incandescence = 1f,
        TwinkleRate = 2f,
        Softness = 1f,
        ScreenSpeed = 0f,
        Turbulence = None,
        Defocus = None,
        Aperture = s_round,
        Radiance = 2.6f,
        Emission = new(UnitsNet.Temperature.FromKelvins(3000d), UnitsNet.Temperature.FromKelvins(12_000d)),
    };

    public static ParticleField BokehLights { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.21f), ShortSideLength.Create(0.033f)) {
            Evenness = 0.4f, Density = 0.32f, Brightness = -0.8f, Levels = 3, Growth = 1.15f, Rise = 0.25f,
        },
        Depth = 2.6f,
        DepthVariation = 0.85f,
        Focus = 1f,
        Fringe = 0.05f,
        Covering = true,
        ScreenSpeed = 0.007f,
        Defocus = ShortSideLength.Create(0.018f),
        Turbulence = None,
        Shutter = NodaTime.Duration.Zero,
        Softness = 0.25f,
        Rim = 0.55f,
        CatEye = 0.45f,
        Twinkle = 0f,
        Radiance = -0.25f,
        Colors = Ramps.Sampled(
            static at => new Unicolour(ColourSpace.RgbLinear, 1d, 0.46d, 0.09d).Mix(new Unicolour(ColourSpace.RgbLinear, 0.16d, 0.52d, 1d), ColourSpace.RgbLinear, at),
            0f, 1f),
        Coating = Ramps.Sampled(
            static at => new Unicolour(ColourSpace.RgbLinear, 0.04d, 0.0184d, 0.0036d, 0.4d)
                .Mix(new Unicolour(ColourSpace.RgbLinear, 0.0064d, 0.0208d, 0.04d, 0.4d), ColourSpace.RgbLinear, at),
            0f, 1f),
    };

    public static ParticleField DustInLight { get; } = Default with {
        Elements = Default.Elements with {
            Density = new Varying<float>(0.85f) {
                Follows = Some<Coverage>(new CoverageSource.Shape(ShapePrimitive.Default with {
                    Width = ShortSideLength.Create(0.64f),
                    Height = ShortSideLength.Create(0.11f),
                    Placement = FieldPlacement.Default with { Rotation = Angle.FromDegrees(28) },
                }, ShortSideLength.Create(0.1f))),
            },
        },
        Colors = Ramps.Sampled(
            static at => new Unicolour(ColourSpace.RgbLinear, 1d, 0.62d, 0.16d).Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.82d, 0.42d), ColourSpace.RgbLinear, at),
            0f, 1f),
        Coating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.025d, 0.02d, 0.015d, 0.9d)),
        Radiance = -0.15f,
    };

    [Description("Places, sizes, and light of the particles, each level farther away than the one before it")]
    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(0.093f), ShortSideLength.Create(0.0024f)) { Density = 0.38f, Brightness = -0.5f, Levels = 3, Growth = 1.15f, Rise = -0.25f };

    [Description("Width of a particle's soft edge as a share of its radius")] public float Softness { get; init; } = 0.9f;
    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    [Description("Short sides the nearest particles travel each second")] public float ScreenSpeed { get; init; } = 0.02f;
    [Description("Rainfall rate controls the range of drop sizes and their concentration")]
    public Option<Speed> Rainfall { get; init; }
    [Description("Largest rain drop diameter")]
    public UnitsNet.Length LargestDrop { get; init; } = UnitsNet.Length.FromMillimeters(4);
    [Description("Downward speed of precipitation. An unset speed uses heading and drift")]
    public Option<Speed> FallSpeed { get; init; }
    [Description("Wind speed across the frame. Positive moves precipitation right")]
    public Speed Crosswind { get; init; }
    [Description("Downward gravitational acceleration")]
    public Acceleration Gravity { get; init; }
    [Description("Physical span of the shorter frame edge at the nearest particle distance")]
    public UnitsNet.Length FrameHeight { get; init; } = s_framing;
    [Description("Extra sway as a share of the distance traveled during the exposure")]
    [Range(0d, 1d)] public float Gusts { get; init; }
    [Description("Where new particles start. Leave unset to scatter them across the frame")]
    public Option<UnitPoint> Emitter { get; init; }
    [Description("Radius of the source as a share of the shorter frame edge")]
    public ShortSideLength EmitterRadius { get; init; } = ShortSideLength.Create(0.1f);
    [Description("Full angle of the launch cone about the heading")]
    public Angle Launch { get; init; }
    [Description("Frame height at which emitted particles bounce. Leave unset for free flight")]
    public Option<Fraction> Floor { get; init; }
    [Description("Extra light at the rim of each defocused disc")]
    [Range(0d, double.PositiveInfinity)] public float Rim { get; init; }
    [Description("How strongly the pupil clips discs toward the corners")]
    [Range(0d, 1d)] public float CatEye { get; init; }
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    public Iris Aperture { get; init; } = s_round;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(0.5d / 24d);
    public ColorRamp Colors { get; init; } = s_dustColors;
    public ColorRamp Coating { get; init; } = s_dustCoating;
    public Blackbody Emission { get; init; } = Blackbody.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(0.0042f);
    [Description("Stops of light particles give off, and none lets them only cover")] public Option<float> Radiance { get; init; } = -0.35f;

    [Description("Share of its temperatures a particle cools through over its life, its light falling as it cools")]
    [Range(0d, 1d)]
    public float Cooling { get; init; }

    [Description("Share of the picture covered by particles too far to see singly")]
    [Range(0d, 1d)]
    public float Haze { get; init; }

    [Description("Radius over which particles gather the light of the picture around them, and none shows them in their own colors")]
    public Option<ShortSideLength> Diffusion { get; init; }

    [Description("Distance of the nearest particles, which hides those behind the scene where its depth is known")]
    public Option<UnitsNet.Length> Nearest { get; init; }

    [Description("Distance of the farthest particles. An unset distance uses the depth ratio")]
    public Option<UnitsNet.Length> Farthest { get; init; }

    private bool Visible => !Elements.IsEmpty && Aperture.Obstruction is not 1d && (Covering || Radiance.IsSome) && Rainfall.ForAll(static rate => rate != Speed.Zero);

    private static double MeanDiameter(Speed rainfall) => double.Pow(rainfall.MillimetersPerHour.ToDouble(), 0.21d) / 4.1d;

    public EffectNeeds Needs => Visible ? Clock.Needs with { Guides = Nearest.IsSome ? [GuideRole.Depth] : [] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Visible ? Option<EffectResult>.None :
                from weather in Fault.Unless(
                    FrameHeight > UnitsNet.Length.Zero && Rainfall.ForAll(static rate => rate > Speed.Zero) && LargestDrop > UnitsNet.Length.Zero
                    && FallSpeed.ForAll(static speed => speed >= Speed.Zero) && double.IsFinite(Gravity.MetersPerSecondSquared.ToDouble()) && Gusts is >= 0f and <= 1f,
                    ImagingReason.Range, (FrameHeight, Rainfall, LargestDrop, FallSpeed, Gravity, Gusts))
                from depths in Fault.Unless(Depth is >= 1f and < float.PositiveInfinity && DepthVariation is >= 0f and < float.PositiveInfinity
                    && Nearest.ForAll(static near => near > UnitsNet.Length.Zero) && Farthest.ForAll(far => Nearest.Exists(near => far >= near)),
                    ImagingReason.Range, (Depth, DepthVariation, Nearest, Farthest))
                from source in Fault.Unless(
                    Emitter.ForAll(_ => EmitterRadius > 0f && Elements.Life.Exists(static life => life > NodaTime.Duration.Zero))
                    && Launch.Radians.ToDouble() is >= 0d and <= double.Tau, ImagingReason.Range, (EmitterRadius, Elements.Life, Launch))
                from optics in Fault.Unless(Softness is >= 0f and < float.PositiveInfinity && Shutter >= NodaTime.Duration.Zero && Fade is >= 0f and <= 1f
                    && Rim is >= 0f and < float.PositiveInfinity && CatEye is >= 0f and <= 1f,
                    ImagingReason.Range, (Softness, Shutter, Fade, Rim, CatEye))
                let velocity = FallSpeed.Match(
                    Some: speed => new Vector2((float)Crosswind.MetersPerSecond, (float)speed.MetersPerSecond) / (float)FrameHeight.Meters,
                    None: () => {
                        (float sine, float cosine) = float.SinCos((float)Heading.Radians);
                        return ScreenSpeed * new Vector2(cosine, -sine);
                    })
                let sway = Turbulence.Share + Gusts * velocity.Length() * (float)Shutter.TotalSeconds
                from eddies in Fault.Unless(sway is >= 0f and < float.PositiveInfinity && (sway is 0f || Eddy > 0f), ImagingReason.Range, (sway, Eddy))
                from occlusion in Nearest.Traverse(near => context.Required(GuideRole.Depth).Map(depth => (Depth: depth, Nearest: (float)near.Meters))).As()
                from inks in (context.Ramp(Colors), context.Ramp(Coating)).Apply(static (colors, coating) => (Colors: colors, Coating: coating)).As()
                let rain = Rainfall.Map(rate => {
                    double mean = MeanDiameter(rate);
                    double limit = LargestDrop.Millimeters.ToDouble() / mean;
                    double count = mean * SpecialFunctions.Expm1(-limit) / (s_diameter * SpecialFunctions.Expm1(-LargestDrop.Millimeters.ToDouble() / s_diameter));
                    return (Radius: mean / s_diameter * (s_framing / FrameHeight), Count: count, Limit: (float)limit);
                }).IfNone((1d, 1d, 0f))
                from size in ShortSideLength.Of(rain.Radius * Elements.Size.Value.Pixels(context.Extent), context.Extent)
                let scatter = Elements with {
                    Size = Elements.Size with { Value = size },
                    Density = Elements.Density.Map(density => (float)(1d - double.Pow(1d - density, rain.Count))),
                }
                from elements in context.Scattered(input, scatter, NoiseSequence.ParticleField, Clock.At(context).Held, reach: 0f)
                from emission in Emission.Glow(context.Working, radiance: 4f * Cooling)
                let extent = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide
                let emitter = Emitter.Map(at => new Vector4((at.Vector - Vector2.One / 2f) * extent, EmitterRadius,
                    Floor.Map(floor => ((float)floor - 0.5f) * extent.Y).IfNone(float.PositiveInfinity))).IfNone(Vector4.Zero)
                let ratio = Farthest.Bind(far => Nearest.Map(near => (float)(far / near))).IfNone(Depth)
                select Some(context.Layer(new ProceduralField.Particles(
                        elements, Softness, velocity, Basis, Eddy, Evolution, ratio, DepthVariation, Focus, Aperture, Fringe, Shutter.TotalSeconds, Fade, Covering,
                        inks.Colors, inks.Coating,
                        emission, Incandescence, Twinkle, TwinkleRate, sway, Defocus.Share, Radiance, Cooling, Covering ? Haze : 0f,
                        occlusion, context.Integration, context.Encoding, emitter, (float)Launch.Radians, Rim, CatEye, rain.Limit,
                        (float)(Gravity.MetersPerSecondSquared.ToDouble() / FrameHeight.Meters.ToDouble())),
                    layer => context.Diffused(layer, input, Diffusion)));
}

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, float Displacement = 0.36f,
    [property: Range(0, (1 << ProceduralField.Bolt.Levels) - 1)] int Branches = 16, float Reach = 0.46f, float Taper = 0.48f,
    [property: Description("Flashes each second")] float Speed = 5f,
    int Seed = 0) : IEffect<Lightning>, IDomains<Lightning> {
    public static Seq<DomainRule<Lightning>> Domains { get; } = [
        DomainRule.Of(static (Lightning state) => state.Displacement, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(0.00085f);
    [Range(0d, 1d)] public float BranchChance { get; init; } = 0.68f;
    [Description("Share of displacement retained at each subdivision")]
    [Range(0d, 1d)] public float Roughness { get; init; } = 0.58f;
    [Range(1, int.MaxValue)] public int Strokes { get; init; } = 3;
    public ShortSideLength GlowReach { get; init; } = ShortSideLength.Create(0.045f);
    [Description("Light around the bolt in stops relative to the channel")] public Option<float> Glow { get; init; } = -1.7f;
    [Description("Stops of extra exposure during a stroke")] public float SceneFlash { get; init; }
    [Description("Brightness of the bolt in stops")] public float Radiance { get; init; } = 2.4f;
    public Unicolour Corona { get; init; } = new(ColourSpace.RgbLinear, 0.1d, 0.24d, 1d);
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public EffectNeeds Needs => Speed is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Length is 0f || (float)Thickness is 0f ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                Depth is >= 0 and <= ProceduralField.Bolt.Levels && Branches is >= 0 and < (1 << ProceduralField.Bolt.Levels)
                && Displacement is >= 0f and < float.PositiveInfinity && Reach is >= 0f and < float.PositiveInfinity && Taper is >= 0f and < float.PositiveInfinity
                && BranchChance is >= 0f and <= 1f && Roughness is >= 0f and <= 1f && Strokes >= 1 && float.IsFinite(Radiance) && float.IsFinite(SceneFlash)
                && Glow.ForAll(float.IsFinite) && float.IsFinite(Speed) && double.IsFinite(Spread.Radians.ToDouble()),
                ImagingReason.Range, (Depth, Branches, Displacement, Reach, Taper, BranchChance, Roughness, Strokes, Radiance, SceneFlash, Glow, Speed, Spread))
            let frame = Placement.Frame(context.Extent)
            let time = Speed * Clock.At(context).Held.TotalSeconds
            let flash = double.Floor(time)
            let phase = (float)((time - flash) * Strokes)
            let pulse = float.Max(1f - (phase - float.Floor(phase)), 1e-4f)
            let seed = HashSeed.Of(NoiseSequence.Lightning, Seed, BitConverter.SingleToUInt32Bits((float)flash))
            let field = context.Field(new ProceduralField.Bolt(
                frame, Length, Thickness, Displacement, Reach, Spread, Taper, 0f, Depth, Branches, seed, Roughness, BranchChance, GlowReach, Glow))
            let channel = Style.Drawn(field, frame, context, seed)
            let emission = new PixelPass.Positional(field,
                new PositionalOperation.Channels(field, ChannelSource.InputAlpha, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputAlpha))
            let corona = new PixelPass.Point(emission, new ColorTransform.Affine(Matrix4x4.Create(
                Style.Fill.Map(context.Working.Linear).IfNone(Vector4.Zero) with { W = 0f }, Vector4.Zero, context.Working.Linear(Corona) with { W = 0f }, Vector4.UnitW)))
            let lit = Glow.IsNone || GlowReach <= 0f ? channel : BlendingMode.Normal.Radiated(corona, channel, 1f, [])
            let light = lit.Exposed(Radiance + float.Log2(pulse))
            select Some<EffectResult>(new EffectResult.Layer(light) { Backdrop = SceneFlash is 0f ? None : Some(input.Exposed(SceneFlash * pulse)) });
}
