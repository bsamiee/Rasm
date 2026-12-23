using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NoiseTexture(float Warp = 0f, int Seed = 0) : IEffect<NoiseTexture>, IDomains<NoiseTexture> {
    public static Seq<DomainRule<NoiseTexture>> Domains { get; } = [
        DomainRule.Of(static (NoiseTexture state) => state.Warp, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    private static readonly WaveNoise s_wave = NoiseBasis.Wave.Default.Noise;
    private static readonly NoiseBasis s_shimmer =
        NoiseBasis.Perlin.Fbm(Octaves.Create(3f, 0.5f, 2.1f)).ThrowIfFail();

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
        Colors = Ramps.Stops(
            (0f, new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.26d)),
            (0.45f, new Unicolour(ColourSpace.RgbLinear, 1d, 0.16d, 0.025d)),
            (1f, new Unicolour(ColourSpace.RgbLinear, 0.48d, 0.015d, 0.008d))),
    });

    public static EffectLook<NoiseTexture> Flow { get; } = new(nameof(Flow), Default with {
        Noise = NoiseSource.Default with {
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(2.48f, 0f, 12.4f), 7.25f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(4f, 0.2f, 3f), 0.5f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(5f, 0.55f, 2.1f), 0.7f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(0.055f),
            ScaleY = ShortSideLength.Create(0.105f),
            DriftY = 0.36f,
            Evolution = 0.65f,
        },
        Warp = 0.11f,
        WarpBasis = NoiseBasis.Perlin.Fbm(Octaves.Create(3f, 0.55f, 2f), 0.3f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(5f, 0.55f, 2f), 0.5f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(5f, 0.52f, 2.05f), 0.15f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.6f)),
            ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(0.19f)),
            DriftX = ShortSideLength.Create(PixelExtent.Reference.Across(0.025f)),
            Evolution = 0.12f,
        },
        Warp = 0.05f,
        WarpBasis = NoiseBasis.Perlin.Fbm(Octaves.Create(3f, 0.5f, 2f)).ThrowIfFail(),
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
        => (Noise.Animated || VortexShape.Exists(static shape => shape.Spin is not 0f) || Sparks.IsSome
                || Leaks.Exists(scatter => Drift is not 0f || scatter.Life.IsSome) ? Clock.Needs : EffectNeeds.None)
            + Sparks.Map(static scatter => scatter.Needs).IfNone(EffectNeeds.None) + Leaks.Map(static scatter => scatter.Needs).IfNone(EffectNeeds.None);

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
               None: () => incandescence.IsSome && Flame.IsNone ? context.Light(field) : context.Layer(field)));
}
