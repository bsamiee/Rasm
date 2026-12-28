using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Effects.Warping;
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
        NoiseBasis.Perlin.Fbm(Octaves.Create(3f, 0.5f, 2.1f, default)).ThrowIfFail();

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
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(1f, 0.5f, 2f, default), VoronoiFeature.F1, 2f, 1f, 0f)),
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
            Basis = new NoiseBasis.Voronoi(Procedural.VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(2.56f, 0.165441f, 2.6f, default), VoronoiFeature.F1, 0.4f, 1f, 1f)),
            ScaleX = ShortSideLength.Create(0.075f),
            ScaleY = ShortSideLength.Create(0.075f),
        },
    };

    public static EffectLook<NoiseTexture> Flow { get; } = new(nameof(Flow), Default with {
        Noise = NoiseSource.Default with {
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(2.48f, 0f, 12.4f, default), 7.25f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(4f, 0.2f, 3f, default), 0.5f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(1f / 6f),
            ScaleY = ShortSideLength.Create(1f / 6f),
            Evolution = 0.3f,
        },
        VortexShape = VortexField.Default,
        Colors = Ramps.Threshold(new Unicolour(ColourSpace.RgbLinear, 0.04d, 0.59d, 0.8d), Fraction.Clamped(0.34f), Fraction.MaxValue, eased: true),
        Extinction = 0.7f,
    };

    public static NoiseTexture Fire { get; } = Default with {
        Noise = NoiseSource.Default with { DriftY = 0.9f, Evolution = 0.5f },
        Placement = FieldPlacement.Default with { Center = UnitPoint.Bottom },
        Flame = FlameShape.Default,
        Sparks = new Scatter(ShortSideLength.Create(0.032f), ShortSideLength.Create(0.0018f)) {
            Density = 0.16f, Brightness = 3f, Sizes = Distribution.PerLevel(0.75f, 1), Life = NodaTime.Duration.FromSeconds(1.1d), Onset = 0.08f,
        },
        Lean = 0.05f,
        Cooling = 1f,
        Incandescence = new Blackbody(UnitsNet.Temperature.FromKelvins(1150), UnitsNet.Temperature.FromKelvins(2050)),
    };

    public static NoiseTexture Smoke { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(5f, 0.55f, 2f, default), 0.5f).ThrowIfFail(),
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(5f, 0.52f, 2.05f, default), 0.15f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(PixelExtent.Reference.Across(0.6f)),
            ScaleY = ShortSideLength.Create(PixelExtent.Reference.Across(0.19f)),
            DriftX = ShortSideLength.Create(PixelExtent.Reference.Across(0.025f)),
            Evolution = 0.12f,
        },
        Warp = 0.05f,
        WarpBasis = NoiseBasis.Perlin.Fbm(Octaves.Create(3f, 0.5f, 2f, default)).ThrowIfFail(),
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
        new NoiseBasis.Wave(WaveNoise.Create(NoiseDimensions.Three, Octaves.Create(2f, 0.186957f, 2f, default), 14.9f, WaveType.Bands, WaveProfile.Sine, Angle.FromRadians(-3), 1.3f));
    public ColorRamp Colors { get; init; } = Ramps.Sampled(
        static value => new Unicolour(ColourSpace.RgbLinear, value, value, value, 0.5d * value * value), 0f, 0.5f, 1f);
    [Range(0d, double.PositiveInfinity)] public float Contrast { get; init; } = 1f;
    [Description("A burning flame in place of the cloud, risen and turned over by the drift and evolution of the noise")] public Option<FlameShape> Flame { get; init; }
    [Description("Horizontal displacement per unit of rise")] public float Lean { get; init; }
    public Option<Scatter> Sparks { get; init; }
    public EmberStyle Embers { get; init; } = EmberStyle.Default;
    public Angle Lighting { get; init; } = Angle.FromDegrees(135);
    [Description("Shadow depth in stops")] public float Shadow { get; init; }
    [Description("Share of the color that follows the side turned to the light in place of density")]
    [Range(0d, 1d)]
    public float Lit { get; init; }
    [Description("Share of the color that follows height from base to top")]
    [Range(0d, 1d)]
    public float Risen { get; init; }
    [Description("Light of the colors in stops")] public float Level { get; init; }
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
        => (Noise.Animated || VortexShape.Exists(static shape => shape.Spin is not 0f) || Sparks.IsSome ? Clock.Needs : EffectNeeds.None)
            + Sparks.Map(static scatter => scatter.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from noise in Noise.Validated()
           from vortex in Fault.Unless(!VortexShape.Exists(static shape => (float)shape.Radius is 0f || shape.Arms < 0), ImagingReason.Range, VortexShape)
           from valid in Fault.Unless(
               Flame.ForAll(static shape => shape.IsValid) && Embers.IsValid && Contrast is >= 0f and < float.PositiveInfinity
               && Extinction.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
               && Cooling is >= 0f and <= 1f && Lit is >= 0f and <= 1f && Risen is >= 0f and <= 1f
               && float.IsFinite(Warp) && float.IsFinite(Lean) && float.IsFinite(Shadow) && float.IsFinite(Level),
               ImagingReason.Range, (Flame, Embers, Contrast, Extinction, Cooling, (Warp, Lean), (Shadow, Lit, Risen, Level)))
           let time = Clock.At(context).Held
           let seconds = (float)time.TotalSeconds
           let frame = Placement.Frame(context.Extent)
           from colors in context.Ramp(Colors)
           from sparks in Sparks.Traverse(scatter => context.Scattered<NoiseTexture>(input, scatter, time, period: 1u)).As()
           from hot in (Flame.IsSome || Sparks.IsSome ? Incandescence.IfNone(Blackbody.Default) : Incandescence)
               .Traverse(emission => emission.Glow(context.Working, radiance: 4f * Cooling)).As()
           let lighting = double.SinCos(Lighting.Radians)
           let body = Flame.Match(
               Some: shape => new ProceduralField.Flame(
                   shape, hot.IfNone(colors), context.Encoding, frame, HashSeed.Of<NoiseTexture>(Seed), Lean, noise.DriftY * seconds, noise.Evolution * seconds),
               None: ProceduralField () => new ProceduralField.DensityLayer(
                   noise, WarpBasis, Warp, time.TotalSeconds, frame, HashSeed.Of<NoiseTexture>(Seed), colors, Incandescence.Bind(_ => hot), context.Encoding,
                   VortexShape, Envelope, Extinction, Contrast, new Vector2((float)lighting.Cos * noise.ScaleX, (float)lighting.Sin * noise.ScaleY), Shadow, Lit, Risen, Level, SourceHeight.Share))
           let layer = sparks.Fold(context.Field(body), (under, placed) => BlendingMode.Normal.Composite(under, context.Field(new ProceduralField.Embers(
               placed with { Travel = new Vector2(noise.DriftX, noise.DriftY) * seconds }, Embers, hot.IfNone(colors), context.Encoding, frame, Placement.Shares(context.Extent), Flame, Lean)), 1f, []))
           from shimmer in Flame.Traverse(flame =>
               from scaleX in ShortSideLength.Of(double.Max(0.032d, 0.14d * flame.Width) * context.Extent.ShortSide, context.Extent)
               from scaleY in ShortSideLength.Of(double.Max(0.06d, 0.24d * flame.Height) * context.Extent.ShortSide, context.Extent)
               let feather = float.Max(0.32f * flame.Width, 1f / context.Extent.ShortSide)
               let plume = new DistanceField.Inverted(new DistanceField.Capsule(
                   new Vector2(0f, 0.24f * flame.Height), new Vector2(Lean * 1.45f * flame.Height, 1.45f * flame.Height), 0.36f * flame.Width, 0.72f * flame.Width))
               let heat = context.Field(new ProceduralField.Focus(plume, frame, feather, Power: 2, Cap: 1f))
               let air = new NoiseSource(s_shimmer, scaleX, scaleY, noise.DriftX, noise.DriftY + 0.45f, noise.Evolution + 0.55f)
               select new PixelPass.Warped(input, [new WarpSample(new CoordinateMap.Displacement(
                   new Displacement.Turbulence(air, new Vector2(0.006f, 0.0026f), time.TotalSeconds, HashSeed.Of<Turbulence>(Seed)),
                   UnitPoint.Center.Vector, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)]) { Share = new VaryingNumber(1f, Coverage: Some(heat)) }).As()
           select Some(shimmer.Match(
               Some: backdrop => new EffectResult.Layer(layer) { Backdrop = Some<PixelPass>(backdrop) },
               None: EffectResult () => Incandescence.IsSome ? new EffectResult.Light(layer) : new EffectResult.Layer(layer)));
}
