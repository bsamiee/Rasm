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
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Starfield(
    float StarExposure = 0f, float Twinkle = 0f, float TwinkleRate = 0f, float NebulaDensity = 0.5f, float NebulaExposure = 0f,
    int Seed = 0) : IEffect<Starfield> {
    public static Starfield Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public NoiseBasis Stars { get; init; } = new NoiseBasis.Voronoi(VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(2.56f, 0.165441f, 2.6f), VoronoiFeature.F1, 0.4f, 1f, 1f));
    public ShortSideLength StarScale { get; init; } = ShortSideLength.Create(0.1f);
    public ShortSideLength StarRadius { get; init; } = ShortSideLength.Create(0.1f);
    public ColorRamp StarColors { get; init; } = Ramps.Grayscale;
    public ColorRamp NebulaColors { get; init; } = Ramps.Grayscale;
    public NoiseSource Nebula { get; init; } =
        NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.56f, 2f), 0.1f, Fractal.Fbm, 0f, 1f)) };
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (context.Ramp(StarColors), context.Ramp(NebulaColors))
            .Apply((stars, clouds) => Some<EffectResult>(new EffectResult.Light(new PixelPass.Generated(context.Extent, new ProceduralField.Starfield(
                Stars, stars, StarScale, StarRadius, StarExposure, Twinkle, TwinkleRate, Nebula, clouds, NebulaDensity, NebulaExposure, context.Encoding,
                Clock.At(context).TotalSeconds, Placement.Frame(context.Extent), HashSeed.Of(NoiseSequence.Starfield, Seed))))))
            .As();
}

public closed record Fog : IEffect<Fog> {
    public sealed record Veil : Fog {
        public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0.85098d);
    }

    public sealed record Depth(float Variation = 0f, int Seed = 0) : Fog {
        [Description("Distance where fog begins")] public UnitsNet.Length Start { get; init; }
        [Description("Distance over which light through fog falls to 1/e")] public UnitsNet.Length Attenuation { get; init; } = UnitsNet.Length.FromFeet(100);
        [Description("Distance past which fog stops")] public Option<UnitsNet.Length> Cutoff { get; init; }
        public NoiseSource Noise { get; init; } =
            NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(4f, 0.2f, 2f), 0f, Fractal.Fbm, 0f, 1f)) };
        public ColorRamp Colors { get; init; } = Ramps.Solid(new Veil().Color);
        public EffectClock Clock { get; init; } = EffectClock.Default;
    }

    public static Fog Default { get; } = new Depth();
    public static Fog Haze { get; } = new Veil {
        Color = new(ColourSpace.RgbLinear, Metering.MiddleGray),
        Amount = 0.35f,
        Diffusion = ShortSideLength.Create(PixelExtent.Reference.Across(0.75f)),
    };

    [Range(0d, 1d)] public float Amount { get; init; } = 1f;
    public Option<ShortSideLength> Diffusion { get; init; }

    public EffectNeeds Needs
        => this switch {
            Veil => EffectNeeds.None,
            Depth depth => new EffectNeeds { Guides = [GuideRole.Depth] } + depth.Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            Veil { Color: var color } => context.Associated([context.Working.Linear(color) with { W = Amount }])
                .Map(texel => Some<PixelPass>(new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)))),
            Depth depth => context.Ramp(depth.Colors).Bind(ramp => RampTable.From(ramp.Sampling, [.. ramp.Samples.Select(sample => sample with { W = sample.W * Amount })])).Map(colors => (context.Camera, context.Guides.Find(GuideRole.Depth))
                .Apply(PixelPass (camera, guide) => new PixelPass.Generated(context.Extent, new ProceduralField.Fog(
                    camera.Lens, guide, colors, context.Encoding, depth.Noise, depth.Variation, depth.Clock.At(context).TotalSeconds, FieldPlacement.Default.Frame(context.Extent),
                    HashSeed.Of(NoiseSequence.Fog, depth.Seed), new Extinction((float)depth.Start.Meters, (float)depth.Attenuation.Meters, depth.Cutoff.Map(static cutoff => (float)cutoff.Meters)))))
                .As()),
        }).Map(layer => layer.Map(EffectResult (held) => new EffectResult.Layer(Diffusion.Fold(
            held, (veiled, radius) => veiled.Times(new PixelPass.Filtered(input.Straight, new ImageFilter.Gaussian(radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)))))));
}

public sealed record NoiseTexture(float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture> {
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

    public static NoiseTexture Sparkle { get; } = VoronoiNoise with {
        Noise = VoronoiNoise.Noise with { Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, s_voronoiOctaves, VoronoiFeature.F1, 1f, 1f, 1f)) },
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

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from colors in context.Ramp(Colors)
           let drawn = new PixelPass.Generated(context.Extent, new ProceduralField.NoiseLayer(
               Noise, WarpBasis, Warp, Clock.At(context).TotalSeconds, Placement.Frame(context.Extent), HashSeed.Of(NoiseSequence.NoiseTexture, Seed), colors,
               Incandescence.Map(emission => emission.Glow(context.Working)), context.Encoding, VortexShape, Envelope, Extinction))
           select Some<EffectResult>(Incandescence.IsSome ? new EffectResult.Light(drawn) : new EffectResult.Layer(drawn));
}

public sealed record ParticleField(
    float Evolution = 1.6f * (24f * 0.05f * 0.5f) / 3200f, float Depth = 4f, float DepthVariation = 1f, float Focus = 1f, float Fringe = 0f, float Fade = 0f, bool Covering = false,
    float Incandescence = 0f, float Twinkle = 0f, float TwinkleRate = 0f) : IEffect<ParticleField> {
    private static readonly ColorRamp s_snow = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.8d));

    public static ParticleField Default { get; } = new();

    public static ParticleField Rain { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(0.01f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.0005f))) {
            Density = 0.5f,
            Brightness = -1f,
            Levels = 4,
            Growth = 1f,
            Rise = 1f,
        },
        Softness = 0.5f,
        Heading = Angle.FromDegrees(-90),
        Speed = ShortSideLength.Create(PixelExtent.Reference.Across(2.5f)),
        Turbulence = None,
        Aperture = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d),
        Covering = true,
        Radiance = None,
    };

    public static ParticleField Snow { get; } = Rain with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(0.03f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.0018f))) {
            Density = 0.5f,
            Brightness = -1.3f,
            Levels = 4,
            Growth = float.Log2(2.5f),
            Rise = 1.3f,
        },
        Softness = 0.6f,
        Speed = ShortSideLength.Create(PixelExtent.Reference.Across(0.3f)),
        Turbulence = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f / 2f)),
        Colors = s_snow,
        Coating = s_snow,
    };

    public static ParticleField Sparks { get; } = Default with {
        Elements = Default.Elements with { Density = 0.3f, Size = ShortSideLength.Create(PixelExtent.Reference.Across(0.0005f)), Brightness = -2.3f, Growth = float.Log2(5f), Rise = 2.3f },
        Softness = 0.3f,
        Heading = Angle.FromDegrees(90),
        Speed = ShortSideLength.Create(PixelExtent.Reference.Across(0.4f)),
        Turbulence = ShortSideLength.Create(PixelExtent.Reference.Across(0.03f / 2f)),
        Emission = Blackbody.Default with { Cool = UnitsNet.Temperature.FromKelvins(1000d) },
        Incandescence = 1f,
    };

    public static EffectLook<ParticleField> CellRain { get; } = new(nameof(CellRain), Default with {
        Covering = true,
        Radiance = None,
        Elements = Default.Elements with { Size = ShortSideLength.Create(PixelExtent.Reference.Across(0.005f)), Brightness = 0f, Growth = 0f, Rise = 0f },
        Softness = 0f,
        Heading = Angle.FromDegrees(-90),
        Defocus = None,
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
    }) { Exposure = 2f, Blend = BlendingMode.Add };

    public static ParticleField Starfield { get; } = Rain with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(0.005f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.000125f))) {
            Density = 0.12f,
            Brightness = -4f,
            Growth = 1f,
            Rise = 4f,
        },
        Softness = 1f,
        Depth = 1f,
        Speed = 0f,
        Defocus = None,
        Emission = new(UnitsNet.Temperature.FromKelvins(3000d), UnitsNet.Temperature.FromKelvins(12_000d)),
        Incandescence = 1f,
        Covering = false,
        Radiance = 0f,
    };

    [Description("Places, sizes, and light of the particles, each level farther away than the one before it")]
    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 10f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.0025f))) {
            Density = 1f,
            Brightness = -1f,
            Levels = 4,
            Growth = 1f,
            Rise = 1f,
        };

    [Description("Width of a particle's soft edge as a share of its radius")] public float Softness { get; init; } = 1f / 1.8f;
    public Angle Heading { get; init; } = Angle.FromRadians(double.Atan2(0.5d, 0.4d));
    public float Speed { get; init; } = 24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * PixelExtent.Reference.Across(1f / 2f);
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 1.6f));
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(0.5d / 24d);
    public ColorRamp Colors { get; init; } = Ramps.White;
    public ColorRamp Coating { get; init; } = Ramps.White;
    public Blackbody Emission { get; init; } = Blackbody.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.12f / 2f / 2f));
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.01f));
    [Description("Stops of light particles give off, and none lets them only cover")] public Option<float> Radiance { get; init; } = 2f;

    public EffectNeeds Needs => Elements.Needs + Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (Elements.IsEmpty, Aperture.Obstruction, Covering || Radiance.IsSome) switch {
            (false, not 1d, true) =>
                from inks in (context.Ramp(Colors), context.Ramp(Coating)).Apply(static (colors, coating) => (Colors: colors, Coating: coating)).As()
                from elements in context.Scattered(input, Elements, NoiseSequence.ParticleField, Clock.At(context), reach: 0f)
                let drawn = new PixelPass.Generated(context.Extent, new ProceduralField.Particles(
                    elements, Softness, Heading, Speed, Basis, Eddy, Evolution, Depth, DepthVariation, Focus, Aperture, Fringe, Shutter.TotalSeconds, Fade, Covering, inks.Colors, inks.Coating,
                    Emission.Glow(context.Working), Incandescence, Twinkle, TwinkleRate, Turbulence.Share, Defocus.Share, Radiance, context.Integration, context.Encoding))
                select Some<EffectResult>(Covering ? new EffectResult.Layer(drawn) : new EffectResult.Light(drawn)),
            _ => Option<EffectResult>.None,
        };
}

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, float Displacement = 0.5f,
    [property: Range(0, int.MaxValue)] int Branches = 3, float Reach = 0.4f, float Taper = 0.5f, float Speed = 1f / 0.05f,
    int Seed = 0) : IEffect<Lightning> {
    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.01f / (5f - 4.5f * 0.5f)));
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.Create(NodaTime.Duration.FromMilliseconds(50));

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        HashSeed seed = HashSeed.Of(NoiseSequence.Lightning, Seed);
        return Some<EffectResult>(new EffectResult.Light(Style.Drawn(
            new PixelPass.Generated(context.Extent, new ProceduralField.Bolt(
                frame, Length, Thickness, Displacement, Reach, Spread, Taper, 2f * Speed * (float)Hold.Held(Clock.At(context)).TotalSeconds, Depth, Branches, seed)),
            frame, context, seed)));
    }
}
