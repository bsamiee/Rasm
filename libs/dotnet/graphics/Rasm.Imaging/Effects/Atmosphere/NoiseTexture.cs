using MathNet.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;
using Blackbody = Rasm.Imaging.Effects.Parameters.Blackbody;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NoiseTexture(float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture> {
    private static readonly Octaves s_voronoiOctaves = Octaves.Create(1f, 0.5f, 2f);
    private static readonly WaveNoise s_wave = NoiseBasis.Wave.Default.Noise;
    private static readonly Polynomial s_smoother = new(0d, 0d, 0d, 10d, -15d, 6d);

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

    public static NoiseTexture LightLeak { get; } = Default with {
        Noise = NoiseSource.Default with { Basis = NoiseBasis.Perlin.Plain, ScaleX = ShortSideLength.Create(1f / 0.7f), ScaleY = ShortSideLength.Create(1f / 0.7f), Evolution = 0.5f },
        Colors = Ramps.Sampled(
            static position => new Unicolour(
                ColourSpace.RgbLinear,
                new Unicolour(ColourSpace.RgbLinear, 1d, 0.7529d, 0.6584d)
                    .Mix(new Unicolour(ColourSpace.RgbLinear, 0.0437d, 0.0116d, 1d), ColourSpace.RgbLinear, Ramps.Share(position, 0.225f, 0.775f)).RgbLinear.Tuple,
                1d - Ramps.Share(position, 0.1f, 0.6f)),
            0.1f, 0.225f, 0.6f),
        Layer = GeneratedLayer.Added,
    };

    public static NoiseTexture Flow { get; } = Default with {
        Noise = NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(2.48f, 0f, 12.4f), 7.25f, Fractal.Fbm, 0f, 1f)), Evolution = 0.15f },
        Warp = 0.0566f,
        Colors = Ramps.Sampled(
            static position => new Unicolour(
                ColourSpace.RgbLinear,
                new Unicolour(ColourSpace.RgbLinear, 0.305d, 0.129d, 1d)
                    .Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.059d, 0.298d), ColourSpace.RgbLinear, s_smoother.Evaluate(Ramps.Share(position, 0.62f, 1.1f))).RgbLinear.Tuple,
                Ramps.Share(position, 0.37f, 0.87f)),
            0.37f, 0.62f, 0.87f, 1f),
        Layer = GeneratedLayer.Added,
    };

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
                ColourSpace.RgbLinear, double.Pow((float)position, 4d)),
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
        Layer = GeneratedLayer.Added,
    };

    public static NoiseTexture Smoke { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(5f, 0.55f, 2f), 0.5f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Across(0.2f, PixelExtent.Reference),
            ScaleY = ShortSideLength.Across(1.5f * 0.2f, PixelExtent.Reference),
            DriftY = ShortSideLength.Across(0.05f, PixelExtent.Reference),
            Evolution = 0.3f,
        },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.04d), Fraction.Clamped(0.4f), Fraction.Clamped(0.8f), eased: true),
        Extinction = 2f,
    };

    public static NoiseTexture Mist { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.45f, 2f), 0f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Across(0.5f, PixelExtent.Reference),
            ScaleY = ShortSideLength.Across(0.5f * 0.5f, PixelExtent.Reference),
            DriftX = ShortSideLength.Across(0.02f, PixelExtent.Reference),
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
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<VortexField> VortexShape { get; init; }
    public Option<FieldEnvelope> Envelope { get; init; }
    public Option<Blackbody> Incandescence { get; init; }
    public Option<float> Extinction { get; init; }

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => RampTable.Of(Colors, context.Working, RampSampling.Endpoint).Map(colors => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.NoiseLayer(
            Noise, WarpBasis, Warp, Clock.At(context).TotalSeconds, Placement.Frame(context.Extent), HashSeed.Of(NoiseStream.NoiseTexture, Seed), colors,
            Incandescence.Map(emission => emission.Glow(context.Working)), context.Encoding, VortexShape, Envelope, Extinction)))));
}
