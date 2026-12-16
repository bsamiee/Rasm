using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Starfield : IEffect<Starfield>, IDomains<Starfield> {
    public static Seq<DomainRule<Starfield>> Domains { get; } = [
        DomainRule.Of(static (Starfield state) => state.StarExposure, static _ => Scale.Free with { Usual = Some((-3d, 3d)) }),
    ];

    private static readonly CoverageLayer s_clumps = new(new CoverageSource.Clouds(NoiseSource.Default with {
        Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.65f, 2f), 0.4f, Fractal.Fbm, 0f, 1f)),
        ScaleX = ShortSideLength.Create(0.4f),
        ScaleY = ShortSideLength.Create(0.4f),
    })) {
        Response = ToneCurve.Validated([
            new UnitPoint(Fraction.Clamped(0.3f), Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.Clamped(0.4f)), new UnitPoint(Fraction.Clamped(0.7f), Fraction.MaxValue)]).ThrowIfFail(),
    };
    private static readonly Coverage s_band = new(
        new CoverageSource.Shape(
            ShapePrimitive.Default with {
                Kind = ShapeKind.Box,
                Width = ShortSideLength.Create(2f),
                Height = ShortSideLength.Create(0.36f),
                Placement = new FieldPlacement(UnitPoint.Center, Angle.FromDegrees(-24)),
            },
            ShortSideLength.Create(0.36f)),
        s_clumps);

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
    public Blackbody Temperature { get; init; } = new(UnitsNet.Temperature.FromKelvins(3200d), UnitsNet.Temperature.FromKelvins(11_000d));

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
        static position => new Unicolour(ColourSpace.RgbLinear, 0.45d, 0.6d, 1d).Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.8d, 0.6d), ColourSpace.RgbLinear, position), 0f, 1f);

    [Description("Share of the sky its clouds of light fill")]
    [Range(0d, 1d)]
    public float NebulaDensity { get; init; } = 0.5f;

    [Description("Stops of light the clouds give off, and none leaves them out")]
    public Option<float> NebulaExposure { get; init; }

    [Description("Depth of the dark lanes, which dim and redden the light behind them")]
    public float Dust { get; init; }

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Clouded => NebulaExposure.IsSome && NebulaDensity > 0f || Dust > 0f;

    public EffectNeeds Needs => !Stars.IsEmpty && (Twinkle * TwinkleRate is not 0f || Speed is not 0f || Flight is not 0f || Stars.Life.Exists(static life => life > NodaTime.Duration.Zero))
        || Clouded && Nebula.Animated ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Stars.IsEmpty && NebulaExposure.IsNone ? Option<EffectResult>.None
            : from colors in StarColors.Match(Some: context.Ramp, None: () => Fin.Succ(Temperature.Glow(context.Working, Warm)))
              from nebula in Clouded ? Nebula.Validated() : Fin.Succ(Nebula)
              from clouds in context.Ramp(NebulaColors)
              let time = Clock.At(context)
              let stars = StarExposure is 0f ? Stars : Stars with { Brightness = Stars.Brightness.Map(stops => stops + StarExposure) }
              from placed in context.Scattered(input, stars, NoiseSequence.Starfield, time, reach: 0f)
              let heading = double.SinCos(Heading.Radians)
              let velocity = Speed * float.Exp2(Parallax * (1 - Stars.Levels)) * new Vector2((float)heading.Cos, (float)heading.Sin)
              let drawn = new PixelPass.Generated(context.Extent, new ProceduralField.Starfield(
                  placed with { Travel = velocity * (float)time.TotalSeconds, Parallax = Parallax, Zoom = Flight * (float)time.TotalSeconds, Flying = Flight is not 0f },
                  colors, velocity * (float)Shutter.TotalSeconds, Flight * (float)Shutter.TotalSeconds, Halo, Spikes, Points, Twinkle, TwinkleRate, nebula, clouds, NebulaDensity, NebulaExposure, Dust,
                  SkyExposure, context.Encoding, Placement.Frame(context.Extent), Placement.Shares(context.Extent)))
              select Some<EffectResult>(SkyExposure is 0f ? new EffectResult.Light(drawn) : new EffectResult.Layer(drawn));
}

public closed record Fog : IEffect<Fog> {
    public sealed record Veil : Fog {
        public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0.85098d);
    }

    public sealed record Depth(float Variation = 0f, int Seed = 0) : Fog, IDomains<Depth> {
        public static Seq<DomainRule<Depth>> Domains { get; } = [
            DomainRule.Of(static (Depth state) => state.Density.Value, static _ => Scale.Free.Within(0d, 20d) with { Usual = Some((0d, 3d)) }),
        ];

        [Range(0f, 20f)] public Varying<float> Density { get; init; } = 1f;
        [Description("Distance where fog begins")] public UnitsNet.Length Start { get; init; }
        [Description("Distance over which light through fog falls to 1/e")] public UnitsNet.Length Attenuation { get; init; } = UnitsNet.Length.FromMeters(300d / double.Log(20d));
        [Description("Distance past which fog stops")] public Option<UnitsNet.Length> Cutoff { get; init; }
        public NoiseSource Noise { get; init; } =
            NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(4f, 0.2f, 2f), 0f, Fractal.Fbm, 0f, 1f)) };
        public ColorRamp Colors { get; init; } = Ramps.Solid(new Veil().Color);
        public EffectClock Clock { get; init; } = EffectClock.Default;

        public Fin<Depth> HalfGone(UnitsNet.Length distance)
            => from valid in Fault.Unless(distance > Start && Attenuation > UnitsNet.Length.Zero && Cutoff.ForAll(end => distance <= end), ImagingReason.Range, distance)
               let density = double.Log(2d) * Attenuation.Meters.ToDouble() / (distance - Start).Meters.ToDouble()
               from calibrated in Property.Of(static (Depth fog) => fog.Density.Value).Written(this, (float)density)
               select calibrated;
    }

    public static Fog Default { get; } = new Depth();
    public static Fog Haze { get; } = new Veil {
        Color = new(ColourSpace.RgbLinear, Metering.MiddleGray),
        Amount = 0.35f,
        Diffusion = ShortSideLength.Create(PixelExtent.Reference.Across(0.75f)),
    };

    [Range(0d, 1d)] public float Amount { get; init; } = 1f;
    public Option<ShortSideLength> Diffusion { get; init; }

    private bool Clear => Amount is 0f || this is Depth { Density: { Value: 0f, Follows.IsNone: true } };

    public EffectNeeds Needs => this is Depth depth && !Clear
        ? new EffectNeeds { Guides = [GuideRole.Depth], Time = depth.Variation is not 0f && depth.Noise.Animated && depth.Clock.Needs.Time }
        : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            { Clear: true } => Fin.Succ(Option<PixelPass>.None),
            Veil { Color: var color } => context.Associated([context.Working.Linear(color) with { W = Amount }])
                .Map(texel => Some<PixelPass>(new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)))),
            Depth depth =>
                from valid in Fault.Unless(depth.Attenuation > UnitsNet.Length.Zero && depth.Density.Value is >= 0f and <= 20f, ImagingReason.Range, (depth.Attenuation, depth.Density.Value))
                from camera in context.View
                from guide in context.Required(GuideRole.Depth)
                from noise in depth.Variation is 0f ? Fin.Succ(depth.Noise) : depth.Noise.Validated()
                from density in context.Varied(input, depth.Density)
                from ramp in context.Ramp(depth.Colors)
                from colors in Amount is 1f ? Fin.Succ(ramp) : RampTable.From(ramp.Sampling, [.. ramp.Samples.Select(sample => sample with { W = sample.W * Amount })])
                let extinction = new Extinction((float)depth.Start.Meters, (float)depth.Attenuation.Meters, depth.Cutoff.Map(static cutoff => (float)cutoff.Meters))
                select Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.Fog(
                    camera.Lens, guide, colors, context.Encoding, noise, depth.Variation, depth.Clock.At(context).TotalSeconds,
                    FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.Fog, depth.Seed), extinction, density))),
        }).Map(layer => layer.Map(EffectResult (held) => new EffectResult.Layer(context.Diffused(held, input, Diffusion))));
}

public sealed record NoiseTexture(float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture>, IDomains<NoiseTexture> {
    public static Seq<DomainRule<NoiseTexture>> Domains { get; } = [
        DomainRule.Of(static (NoiseTexture state) => state.Warp, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    private static readonly Octaves s_voronoiOctaves = Octaves.Create(1f, 0.5f, 2f);
    private static readonly WaveNoise s_wave = NoiseBasis.Wave.Default.Noise;

    public static NoiseTexture Default { get; } = new();

    public static NoiseTexture TurbulentNoise { get; } = Default with { Noise = Default.Noise with { Evolution = 0.3f } };

    public static NoiseTexture BlockNoise { get; } = Default with { Noise = Default.Noise with { Basis = NoiseBasis.White.Default } };

    public static NoiseTexture Diamonds { get; } = Default with {
        Noise = Default.Noise with {
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F2, 2f, 0f, 0f)),
        },
    };

    public static NoiseTexture VoronoiNoise { get; } = TurbulentNoise with {
        Noise = TurbulentNoise.Noise with { Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, s_voronoiOctaves, VoronoiFeature.F1, 2f, 1f, 0f)) },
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

    public static EffectLook<NoiseTexture> LightLeak { get; } = new(nameof(LightLeak), Default with {
        Noise = NoiseSource.Default with { Basis = NoiseBasis.Perlin.Plain, ScaleX = ShortSideLength.Create(1f / 0.7f), ScaleY = ShortSideLength.Create(1f / 0.7f), Evolution = 0.5f },
        Colors = Ramps.Sampled(
            static position => new Unicolour(
                ColourSpace.RgbLinear,
                new Unicolour(ColourSpace.RgbLinear, 1d, 0.7529d, 0.6584d)
                    .Mix(new Unicolour(ColourSpace.RgbLinear, 0.0437d, 0.0116d, 1d), ColourSpace.RgbLinear, Ramps.Share(position, 0.225f, 0.775f)).RgbLinear.Tuple,
                1d - Ramps.Share(position, 0.1f, 0.6f)),
            0.1f, 0.225f, 0.6f),
    }) { Blend = BlendingMode.Add };

    public static EffectLook<NoiseTexture> Flow { get; } = new(nameof(Flow), Default with {
        Noise = NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(2.48f, 0f, 12.4f), 7.25f, Fractal.Fbm, 0f, 1f)), Evolution = 0.15f },
        Warp = 0.0566f,
        Colors = Ramps.Sampled(
            static position => new Unicolour(
                ColourSpace.RgbLinear,
                new Unicolour(ColourSpace.RgbLinear, 0.305d, 0.129d, 1d)
                    .Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.059d, 0.298d), ColourSpace.RgbLinear, Polynomial.Evaluate(Ramps.Share(position, 0.62f, 1.1f), [0d, 0d, 0d, 10d, -15d, 6d])).RgbLinear.Tuple,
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
        Colors = Ramps.Sampled(
            static position => new Unicolour(ColourSpace.RgbLinear, 0d).Mix(
                new Unicolour(ColourSpace.RgbLinear, double.Pow(0.8d * 2d * 0.134d + 0.2d, 4d), double.Pow(0.8d * 2d * 0.431d + 0.2d, 4d), double.Pow(0.8d * 2d * 0.5d + 0.2d, 4d)),
                ColourSpace.RgbLinear, double.Pow(position, 4d)),
            0f, 0.5f, 1f),
    };

    public static NoiseTexture Fire { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(4f, 0.5f, 2f), 1f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.5f / 0.7f),
            ScaleY = ShortSideLength.Create(1f / 0.7f),
            DriftY = 5f,
        },
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 1d), Fraction.Clamped(0.17f), Fraction.MaxValue),
        Envelope = FieldEnvelope.Default,
        Incandescence = Blackbody.Default,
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
        Extinction = 2f,
    };

    public static NoiseTexture Mist { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.45f, 2f), 0f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.5f)),
            ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(0.5f * 0.5f)),
            DriftX = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f)),
            Evolution = 0.1f,
        },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.7d), Fraction.Clamped(0.3f), Fraction.Clamped(0.9f), eased: true),
        Extinction = 0.6f,
    };

    public NoiseSource Noise { get; init; } = NoiseSource.Default with { ScaleX = ShortSideLength.Create(1f / 5f), ScaleY = ShortSideLength.Create(1f / 5f) };
    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public NoiseBasis WarpBasis { get; init; } =
        new NoiseBasis.Wave(WaveNoise.Create(NoiseDimensions.Three, Octaves.Create(2f, 0.186957f, 2f), 14.9f, WaveType.Bands, WaveProfile.Sine, Angle.FromRadians(-3), 1.3f));
    public ColorRamp Colors { get; init; } = Ramps.Grayscale;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<VortexField> VortexShape { get; init; }
    public Option<FieldEnvelope> Envelope { get; init; }
    public Option<Blackbody> Incandescence { get; init; }
    public Option<float> Extinction { get; init; }

    public EffectNeeds Needs => Noise.Animated || VortexShape.Exists(static shape => shape.Spin is not 0f) ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from noise in Noise.Validated()
           from vortex in Fault.Unless(!VortexShape.Exists(static shape => (float)shape.Radius is 0f), ImagingReason.Range, VortexShape)
           from colors in context.Ramp(Colors)
           let drawn = new PixelPass.Generated(context.Extent, new ProceduralField.NoiseLayer(
               noise, WarpBasis, Warp, Clock.At(context).TotalSeconds, Placement.Frame(context.Extent), HashSeed.Of(NoiseSequence.NoiseTexture, Seed), colors,
               Incandescence.Map(emission => emission.Glow(context.Working)), context.Encoding, VortexShape, Envelope, Extinction))
           select Some<EffectResult>(Incandescence.IsSome ? new EffectResult.Light(drawn) : new EffectResult.Layer(drawn));
}

public sealed record ParticleField(
    float Evolution = 1.6f * (24f * 0.05f * 0.5f) / 3200f, float Depth = 6f, float DepthVariation = 1f, float Focus = 0.5f, float Fringe = 0f, float Fade = 0f, bool Covering = false,
    float Incandescence = 0f, float Twinkle = 0.4f, float TwinkleRate = 1.5f) : IEffect<ParticleField>, IDomains<ParticleField> {
    public static Seq<DomainRule<ParticleField>> Domains { get; } = [
        DomainRule.Of(static (ParticleField state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    private static readonly ColorRamp s_snow = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.8d));
    private static readonly Iris s_round = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);

    public static ParticleField Default { get; } = new();

    public static ParticleField Rain { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.05f), ShortSideLength.Create(0.0012f)) { Density = 0.15f, Levels = 4, Growth = 0.6f },
        Depth = 8f,
        Focus = 0.7f,
        Twinkle = 0f,
        Softness = 0.8f,
        Heading = Angle.FromDegrees(-82),
        Speed = 4f,
        Turbulence = None,
        Defocus = ShortSideLength.Create(0.0025f),
        Aperture = s_round,
        Covering = true,
        Coating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.7d)),
        Radiance = 4.5f,
        Diffusion = ShortSideLength.Create(0.25f),
        Haze = 0.12f,
        Nearest = UnitsNet.Length.FromMeters(1),
    };

    public static ParticleField Snow { get; } = Rain with {
        Elements = new Scatter(ShortSideLength.Create(0.035f), ShortSideLength.Create(0.002f)) { Density = 0.5f, Levels = 5, Growth = 1.1f },
        Focus = 0.8f,
        Softness = 0.9f,
        Heading = Angle.FromDegrees(-72),
        Speed = 0.25f,
        Turbulence = ShortSideLength.Create(0.012f),
        Eddy = ShortSideLength.Create(0.15f),
        Defocus = ShortSideLength.Create(0.006f),
        Colors = s_snow,
        Coating = s_snow,
        Radiance = 0f,
        Diffusion = None,
        Haze = 0.015f,
    };

    public static ParticleField Sparks { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.0011f)) {
            Density = 0.3f,
            Brightness = -1f,
            Levels = 3,
            Growth = 0.8f,
            Rise = 1.5f,
            Life = NodaTime.Duration.FromSeconds(1.6d),
            Onset = 0.05f,
        },
        Depth = 5f,
        Fade = 1f,
        Incandescence = 1f,
        Aperture = Iris.Create(6, double.Pi / 3d, 0.5d, 0d, 1d),
        Twinkle = 0.3f,
        TwinkleRate = 6f,
        Softness = 0.6f,
        Heading = Angle.FromDegrees(84),
        Speed = 0.45f,
        Turbulence = ShortSideLength.Create(0.035f),
        Eddy = ShortSideLength.Create(0.12f),
        Defocus = ShortSideLength.Create(0.002f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 16d),
        Emission = new(UnitsNet.Temperature.FromKelvins(900d), UnitsNet.Temperature.FromKelvins(2400d)),
        Cooling = 1f,
        Radiance = 6f,
    };

    public static EffectLook<ParticleField> CellRain { get; } = new(nameof(CellRain), Default with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 10f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.005f))) { Density = 1f, Levels = 4 },
        Depth = 4f,
        Focus = 1f,
        Twinkle = 0f,
        Covering = true,
        Radiance = None,
        Softness = 0f,
        Heading = Angle.FromDegrees(-90),
        Speed = 24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * PixelExtent.Reference.Across(1f / 2f),
        Turbulence = ShortSideLength.Create(PixelExtent.Reference.Across(0.12f / 2f / 2f)),
        Eddy = ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 1.6f)),
        Defocus = None,
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
    }) { Exposure = 2f, Blend = BlendingMode.Add };

    public static ParticleField Starfield { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.02f), ShortSideLength.Create(0.0008f)) { Density = 0.2f, Brightness = -2f, Levels = 4, Growth = 0.3f, Rise = 3f },
        Depth = 1f,
        Incandescence = 1f,
        TwinkleRate = 2f,
        Softness = 1f,
        Speed = 0f,
        Turbulence = None,
        Defocus = None,
        Aperture = s_round,
        Radiance = 2f,
        Emission = new(UnitsNet.Temperature.FromKelvins(3000d), UnitsNet.Temperature.FromKelvins(12_000d)),
    };

    [Description("Places, sizes, and light of the particles, each level farther away than the one before it")]
    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(0.07f), ShortSideLength.Create(0.0016f)) { Density = 0.4f, Brightness = -1f, Levels = 4, Growth = 1f };

    [Description("Width of a particle's soft edge as a share of its radius")] public float Softness { get; init; } = 0.9f;
    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    [Description("Short sides the nearest particles travel each second")] public float Speed { get; init; } = 0.015f;
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    public Iris Aperture { get; init; } = s_round;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(0.5d / 24d);
    public ColorRamp Colors { get; init; } = Ramps.White;
    public ColorRamp Coating { get; init; } = Ramps.White;
    public Blackbody Emission { get; init; } = Blackbody.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(0.008f);
    [Description("Stops of light particles give off, and none lets them only cover")] public Option<float> Radiance { get; init; } = 0.5f;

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

    private bool Visible => !Elements.IsEmpty && Aperture.Obstruction is not 1d && (Covering || Radiance.IsSome);

    public EffectNeeds Needs => Visible ? Clock.Needs with { Guides = Nearest.IsSome ? [GuideRole.Depth] : [] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Visible ? Option<EffectResult>.None :
                from eddies in Fault.Unless(Turbulence.IsNone || Eddy > 0f, ImagingReason.Range, Eddy)
                from occlusion in Nearest.Traverse(near => context.Required(GuideRole.Depth).Map(depth => (Depth: depth, Nearest: (float)near.Meters))).As()
                from inks in (context.Ramp(Colors), context.Ramp(Coating)).Apply(static (colors, coating) => (Colors: colors, Coating: coating)).As()
                from elements in context.Scattered(input, Elements, NoiseSequence.ParticleField, Clock.At(context), reach: 0f)
                let drawn = context.Diffused(
                    new PixelPass.Generated(context.Extent, new ProceduralField.Particles(
                        elements, Softness, Heading, Speed, Basis, Eddy, Evolution, Depth, DepthVariation, Focus, Aperture, Fringe, Shutter.TotalSeconds, Fade, Covering, inks.Colors, inks.Coating,
                        Emission.Glow(context.Working, radiance: 4f * Cooling), Incandescence, Twinkle, TwinkleRate, Turbulence.Share, Defocus.Share, Radiance, Cooling, Covering ? Haze : 0f,
                        occlusion, context.Integration, context.Encoding)),
                    input, Diffusion)
                select Some<EffectResult>(Covering ? new EffectResult.Layer(drawn) : new EffectResult.Light(drawn));
}

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, float Displacement = 0.5f,
    [property: Range(0, int.MaxValue)] int Branches = 3, float Reach = 0.4f, float Taper = 0.5f, float Speed = 1f / 0.05f,
    int Seed = 0) : IEffect<Lightning>, IDomains<Lightning> {
    public static Seq<DomainRule<Lightning>> Domains { get; } = [
        DomainRule.Of(static (Lightning state) => state.Displacement, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.01f / (5f - 4.5f * 0.5f)));
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.Create(NodaTime.Duration.FromMilliseconds(50));

    public EffectNeeds Needs => Speed is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        HashSeed seed = HashSeed.Of(NoiseSequence.Lightning, Seed);
        return Some<EffectResult>(new EffectResult.Light(Style.Drawn(
            new PixelPass.Generated(context.Extent, new ProceduralField.Bolt(
                frame, Length, Thickness, Displacement, Reach, Spread, Taper, 2f * Speed * (float)Hold.Held(Clock.At(context)).TotalSeconds, Depth, Branches, seed)),
            frame, context, seed)));
    }
}
