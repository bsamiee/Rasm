using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A sun behind a cloud. Its light comes through where the cloud is thin and gathers around the place it stands")]
public sealed record Backlight([property: Description("Place of the sun in the picture")] UnitPoint Place) {
    [Description("Light added around the sun, over the light an even spread sends to the eye")]
    [Range(0d, 64d), Usual(0d, 4d)] public float Light { get; init; } = 2f;

    [Description("How closely that light gathers around the sun")]
    [Range(-0.99d, 0.99d), Usual(0.5d, 0.9d)] public float Gathering { get; init; } = 0.75f;

    [Description("How far the eye stands before the cloud. A nearer eye sees a smaller glow")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Distance { get; init; } = ShortSideLength.Create(1f);
}

public sealed record NoiseTexture([property: Usual(0d, 0.5d)] float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture> {
    private static readonly NoiseSource s_mist = NoiseSource.Default with {
        ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.6f)),
        ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(0.19f)),
        DriftX = ShortSideLength.Create(PixelExtent.Reference.Across(0.025f)),
        Evolution = 0.12f,
    };

    public static NoiseTexture Default { get; } = new();

    public static NoiseTexture TurbulentNoise { get; } = Default with { Noise = Default.Noise with { Evolution = 0.3f } };

    public static NoiseTexture BlockNoise { get; } = Default with { Noise = Default.Noise with { Basis = White.Default } };

    public static NoiseTexture Diamonds { get; } = Default with {
        Noise = Default.Noise with { Basis = Voronoi.Lattice with { Feature = VoronoiFeature.F2 }, Octaves = Octaves.Single },
    };

    public static NoiseTexture VoronoiNoise { get; } = TurbulentNoise with {
        Noise = TurbulentNoise.Noise with { Basis = Voronoi.Default, Octaves = new Octaves { Detail = 1f } },
    };

    public static NoiseTexture VoronoiCells { get; } = Default with {
        Noise = Default.Noise with { Basis = Voronoi.Cracks, Octaves = Octaves.Single, DriftY = -0.6f },
    };

    public static NoiseTexture Waves { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = WaveNoise.Default with { DetailScale = 2f },
            Distortion = 0.1167f,
            ScaleX = ShortSideLength.Create(float.Tau / 20f),
            ScaleY = ShortSideLength.Create(float.Tau / 20f),
            DriftX = -0.3f / 20f,
        },
    };

    public static NoiseTexture Shards { get; } = VoronoiNoise with {
        Noise = VoronoiNoise.Noise with {
            Basis = Voronoi.Default with { Exponent = 0.4f, Smoothness = 1f },
            Octaves = new Octaves { Detail = 2.56f, Roughness = 0.165441f, Lacunarity = 2.6f },
            ScaleX = ShortSideLength.Create(0.075f),
            ScaleY = ShortSideLength.Create(0.075f),
        },
    };

    public static EffectLook<NoiseTexture> Flow { get; } = new(nameof(Flow), Default with {
        Noise = NoiseSource.Default with {
            Octaves = new Octaves { Detail = 2.48f, Roughness = 0f, Lacunarity = 12.4f },
            Distortion = 2.03f,
            Evolution = 0.15f,
        },
        Warp = 0.0566f,
        Bend = Default.Bend with { ScaleX = NoiseSource.Default.ScaleX, ScaleY = NoiseSource.Default.ScaleY, Evolution = 0.15f },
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
            Octaves = new Octaves { Detail = 4f, Roughness = 0.2f, Lacunarity = 3f },
            Distortion = 0.14f,
            ScaleX = ShortSideLength.Create(1f / 6f),
            ScaleY = ShortSideLength.Create(1f / 6f),
            Evolution = 0.3f,
        },
        VortexShape = VortexField.Default,
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.04d, 0.59d, 0.8d), Fraction.Clamped(0.34f), Fraction.MaxValue, eased: true),
        Extinction = 0.7f,
    };

    public static NoiseTexture Smoke { get; } = Default with {
        Noise = NoiseSource.Default with {
            Octaves = new Octaves { Detail = 5f, Roughness = 0.55f },
            Distortion = 0.14f,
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
        Noise = s_mist with { Octaves = new Octaves { Detail = 5f, Roughness = 0.52f, Lacunarity = 2.05f }, Distortion = 0.042f },
        Warp = 0.05f,
        Bend = s_mist with { Octaves = new Octaves { Detail = 3f } },
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.88d, 0.92d, 0.97d), Fraction.Clamped(0.28f), Fraction.Clamped(0.88f), eased: true),
        Extinction = 0.68f,
        Shadow = 0.32f,
        Contrast = 1.2f,
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        SourceHeight = ShortSideLength.Create(0.62f),
    };

    [Description("Mist that the sun behind it shines through")]
    public static NoiseTexture SunlitMist { get; } = Mist with { Sun = new Backlight(new UnitPoint(Fraction.Clamped(0.68f), Fraction.Clamped(0.28f))) };

    public NoiseSource Noise { get; init; } = NoiseSource.Default with { ScaleX = ShortSideLength.Create(1f / 5f), ScaleY = ShortSideLength.Create(1f / 5f) };
    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    [Description("Noise whose level the warp moves the pattern by")]
    public NoiseSource Bend { get; init; } = new(
        new WaveNoise { Phase = Angle.FromRadians(-3), DetailScale = 1.3f }, ShortSideLength.Create(1f / 5f), ShortSideLength.Create(1f / 5f)) {
        Octaves = new Octaves { Roughness = 0.186957f }, Distortion = 0.5532f,
    };
    public ColorRamp Colors { get; init; } = Ramps.Sampled(
        static value => new Unicolour(ColourSpace.RgbLinear, value, value, value, 0.5d * value * value), 0f, 0.5f, 1f);
    [Range(0d, double.PositiveInfinity)] public float Contrast { get; init; } = 1f;
    public Angle Lighting { get; init; } = Angle.FromDegrees(135);
    [Description("Shadow depth in stops")] public float Shadow { get; init; }
    [Description("Share of the color that follows the side turned to the light in place of density")]
    [Range(0d, 1d)]
    public float Lit { get; init; }
    [Description("Share of the color that follows height from base to top")]
    [Range(0d, 1d)]
    public float Risen { get; init; }
    [Description("Light of the colors in stops")] public float Level { get; init; }
    [Description("Distance wind has carried the cloud to the right for each distance it rose, as it shears smoke")]
    [Usual(-2d, 2d)] public float Lean { get; init; }
    public Option<Backlight> Sun { get; init; }
    [Description("Height over which the cloud thins to clear")] public Option<ShortSideLength> SourceHeight { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<VortexField> VortexShape { get; init; }
    public Option<FieldEnvelope> Envelope { get; init; }
    public Option<Blackbody> Incandescence { get; init; }
    [Description("Light lost as the glow cools, from constant brightness to the fourth power of absolute temperature")]
    [Range(0d, 1d)]
    public float Cooling { get; init; }
    public Option<float> Extinction { get; init; }

    public EffectNeeds Needs
        => Noise.Animated || (Warp is not 0f && Bend.Animated) || VortexShape.Exists(static shape => shape.Spin is not 0f) ? Clock.Needs : EffectNeeds.None;

    [Description("A noise drawn at every few pixels of a large picture reads as far as it is laid back smooth from, in windows that start on one of those pixels")]
    public Option<EffectReach> Reach(EffectContext context) => Step(context.Canvas) is > 1 and var step ? new EffectReach(2 * step, step) : new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from vortex in Fault.Unless(!VortexShape.Exists(static shape => (float)shape.Radius is 0f || shape.Arms < 0), ImagingReason.Range, VortexShape)
           from valid in Fault.Unless(
               Contrast is >= 0f and < float.PositiveInfinity && Extinction.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
               && Cooling is >= 0f and <= 1f && Lit is >= 0f and <= 1f && Risen is >= 0f and <= 1f
               && float.IsFinite(Warp) && float.IsFinite(Lean) && float.IsFinite(Shadow) && float.IsFinite(Level),
               ImagingReason.Range, (Contrast, Extinction, Cooling, (Warp, Lean), (Shadow, Lit, Risen, Level)))
           from colors in context.Ramp(Colors)
           from glow in Incandescence.Traverse(emission => emission.Glow(context.Working, radiance: 4f * Cooling)).As()
           select Some<EffectResult>(new EffectResult.Layer(context.Field(new ProceduralField.DensityLayer(
               this, Clock.At(context).Held.TotalSeconds, context.Frame(Placement), context.Seeded(Seed), colors, glow, context.Encoding,
               Sun.Map(sun => Vector2.Transform(context.Canvas.Point(sun.Place.Vector), Placement.Frame(context.Canvas)))) { Step = Step(context.Canvas) })) { AddsLight = Incandescence.IsSome });

    [Description("Pixels of a picture from one place of the noise that is drawn to the next, by the size of the whole picture and at least 16 to the shorter wave")]
    private int Step(PixelExtent canvas) {
        int rate = canvas.ShortSide / PixelExtent.Reference.ShortSide;
        return Noise.Basis is White || rate < 2 ? 1
            : int.Max(1, int.Min(rate * (Noise.Basis is Voronoi ? 2 : 1), int.CreateSaturating(double.Min(double.Abs(Noise.ScaleX), double.Abs(Noise.ScaleY)) * canvas.ShortSide / 16d)));
    }
}
