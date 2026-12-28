using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StarInstrument(
    [property: Description("Diameter of the pupil, from corner to corner when it has edges")] UnitsNet.Length Aperture,
    [property: Description("Half width of the sky the spread of one star covers")][property: Range(0d, 1d, MinimumIsExclusive = true, MaximumIsExclusive = true)] Angle Field) {
    public static StarInstrument Hubble { get; } = new(UnitsNet.Length.FromMeters(2.4d), Angle.FromDegrees(0.02d)) {
        Obstruction = 0.33f, Vanes = 4, VaneWidth = UnitsNet.Length.FromMillimeters(53d), VaneAngle = Angle.FromDegrees(45d),
    };

    public static StarInstrument Newtonian { get; } = new(UnitsNet.Length.FromMillimeters(200d), Angle.FromDegrees(0.15d)) {
        Obstruction = 0.28f, Vanes = 4, VaneWidth = UnitsNet.Length.FromMillimeters(1.5d),
    };

    public static StarInstrument Refractor { get; } = new(UnitsNet.Length.FromMillimeters(100d), Angle.FromDegrees(0.1d));

    [Description("Diameter of the central obstruction as a share of the pupil's")]
    [Range(0d, 0.95d)]
    public float Obstruction { get; init; }

    [Description("Edges of the pupil, 0 for a round one")]
    [Range(0, 16)]
    public int Edges { get; init; }

    public Angle EdgeAngle { get; init; }

    [Description("Vanes from the obstruction to the rim. Each makes two spikes at a right angle to it")]
    [Range(0, 12)]
    public int Vanes { get; init; }

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length VaneWidth { get; init; } = UnitsNet.Length.FromMillimeters(1d);
    public Angle VaneAngle { get; init; }

    [Description("Middle of the red, green and blue bands in nanometers")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Vector3 Bands { get; init; } = new(610f, 550f, 465f);

    [Description("Width of a band as a share of its middle")]
    [Range(0d, 1d)]
    public float Bandwidth { get; init; } = 0.25f;

    [Description("Texels along a side of the recorded spread")]
    [Range(16, 1024)]
    public int Resolution { get; init; } = 256;

    [Description("Fours of points averaged over each texel, more for a star whose rings are finer than one. 0 for as many as its size needs")]
    [Range(0, 256)]
    public int Samples { get; init; } = 16;

    [Description("Distance from the middle of the spread to the first dark ring in texels, in light of 550 nanometers")]
    internal double Airy => 1.21967d * 550e-9d / Aperture.Meters.ToDouble() * Resolution / (2d * Field.Radians.ToDouble());

    internal double Fringe => 2d * double.Sqrt((1d - Obstruction) / ((1d + Obstruction) * double.Pi * double.Pi * double.Pi));

    internal Fin<Unit> Valid => Fault.Unless(Edges is 0 or >= 3 && Resolution >= 16 && Vanes * VaneWidth.Meters < Aperture.Meters, ImagingReason.Range, (Edges, Resolution, Vanes, VaneWidth, Aperture));
}

public sealed record Starfield : IEffect<Starfield> {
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
            Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(6f, 0.65f, 2f, default), 0.4f).ThrowIfFail(),
            ScaleX = ShortSideLength.Create(0.4f),
            ScaleY = ShortSideLength.Create(0.4f),
        })) {
            Response = ResponseCurve.Validated([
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
        Stars = Default.Stars with {
            Spacing = ShortSideLength.Create(1f / 24f),
            Density = 0.6f,
            Brightness = -4f,
            Levels = 16,
            Lights = Patterns.Distribution.PerLevel(2f, 16),
            Sizes = Patterns.Distribution.PerLevel(0.15f, 16),
        },
        Flight = 6f,
        SkyExposure = -8f,
    };

    public static Starfield NakedEye { get; } = Default with {
        Stars = Magnitudes(count: 1350, faintest: 6.5f, brightest: -1.5f),
        View = Angle.FromDegrees(60d),
        Halo = 0.1f,
        HaloRadius = ShortSideLength.Create(0.0016f),
        SkyExposure = -8f,
    };

    public static Starfield Globular { get; } = Default with {
        Stars = Magnitudes(count: 700, faintest: 7f, brightest: 0f, slope: 0.36f),
        Clusters = Clustering.At(UnitPoint.Center, ShortSideLength.Create(0.8f), members: 60_000f) with { Shape = ClusterShape.Globular },
        View = Angle.FromDegrees(0.3d),
        Halo = 0.08f,
        SkyExposure = -9f,
    };

    public static Starfield DeepField { get; } = Default with {
        Stars = Magnitudes(count: 7000, faintest: 8f, brightest: -2f, slope: 0.34f),
        Instrument = StarInstrument.Hubble,
        View = Angle.FromDegrees(0.1d),
        SkyExposure = -9f,
    };

    [Description("Stars across the frame between two magnitudes, their count growing tenfold every 1 / slope magnitudes. Light is 1 at the reference magnitude")]
    public static Scatter Magnitudes(int count, float faintest, float brightest, float slope = 0.5f, float reference = 3f) {
        const float Decades = 0.4f;
        return new(ShortSideLength.Create(1f), ShortSideLength.Create(0.0007f)) {
            ExpectedCount = count,
            Levels = 7,
            Lights = new Patterns.Distribution.Power(slope / Decades) { Least = float.Exp10(Decades * (reference - faintest)), Most = float.Exp10(Decades * (reference - brightest)) },
        };
    }

    [Description("Places, sizes, and light of the stars, each level brighter and rarer than the one before it")]
    public Scatter Stars { get; init; } = new(ShortSideLength.Create(1f / 130f), ShortSideLength.Create(0.0009f)) {
        Brightness = -5.8f,
        Levels = 8,
        Lights = Patterns.Distribution.PerLevel(4f / 3f, 8),
        Sizes = Patterns.Distribution.PerLevel(0.12f, 8),
    };

    [Description("Clusters of stars beside those spread over the sky")]
    public Option<Clustering> Clusters { get; init; }

    [Description("Telescope whose pupil spreads each star, in place of the halo and spikes below")]
    public Option<StarInstrument> Instrument { get; init; }

    [Description("Sky the short side of the frame covers")]
    [Range(0d, double.Pi, MinimumIsExclusive = true)] public Angle View { get; init; } = Angle.FromDegrees(40d);

    [Description("Angle of the middle of the frame from the zenith. Twinkling and the loss of light in air grow toward the horizon")]
    public Angle Zenith { get; init; }

    [Description("Optical depth of red, green and blue air at the zenith")]
    [Range(0d, double.PositiveInfinity)] public Vector3 AirOpacity { get; init; }

    [Description("Exposure adjustment in stops for the stars alone")]
    [Usual(-3d, 3d)] public float StarExposure { get; init; }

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

    [Description("Share of a star's light scattered into a halo")]
    [Range(0d, 1d)]
    public float Halo { get; init; } = 0.02f;

    [Description("Distance at which the halo starts to fall")]
    public ShortSideLength HaloRadius { get; init; } = ShortSideLength.Create(0.0018f);

    [Description("Half the power of distance the halo falls by")]
    [Range(1.05d, 4d)]
    public float HaloFalloff { get; init; } = 1.5f;

    [Description("Share of a star's light in its spikes")]
    [Range(0d, 1d)]
    public float Spikes { get; init; }

    [Description("Spikes of each star")]
    [Range(2, 16)]
    public int Points { get; init; } = 4;

    [Description("Distance at which a spike has half its light")]
    public ShortSideLength SpikeLength { get; init; } = ShortSideLength.Create(0.006f);

    [Description("Width of a spike over that of the star")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true), Usual(0.5d, 4d)] public float SpikeWidth { get; init; } = 1f;

    public Angle SpikeRotation { get; init; }

    [Description("Stops the light of a star swings by as it twinkles at the zenith")]
    [Range(0d, double.PositiveInfinity), Usual(0d, 2d)] public float Twinkle { get; init; }

    [Description("Swings of a twinkling star each second")]
    [Range(0d, double.PositiveInfinity), Usual(0d, 12d)] public float TwinkleRate { get; init; } = 3f;

    [Description("How far the swings of red and blue part for each mass of air past the first")]
    [Range(0d, 1d)]
    public float TwinkleColor { get; init; } = 0.3f;

    [Description("Light under which a star ends")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public float Floor { get; init; } = 1e-4f;

    [Description("Stars of a level one pixel holds before it takes their mean, and 0 draws every star")]
    [Range(0d, double.PositiveInfinity)] public float Crowding { get; init; } = 4f;

    public Angle Heading { get; init; }

    [Description("Short sides the brightest stars drift each second")]
    [Usual(0d, 0.1d)] public float Speed { get; init; }

    [Description("Doublings of drift across one level, so fainter stars pass slower")]
    [Usual(0d, 2d)] public float Parallax { get; init; } = 0.5f;

    [Description("Levels the view flies past each second, away from the center, each level one distance nearer than the one before it")]
    public float Flight { get; init; }

    [Description("Time the shutter stays open, drawing moving stars as streaks")]
    [Range(0d, double.PositiveInfinity)] public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(1d / 48d);

    public NoiseSource Nebula { get; init; } = NoiseSource.Default with {
        Basis = NoiseBasis.Perlin.Fbm(Octaves.Create(6f, 0.56f, 2f, default), 0.6f).ThrowIfFail(),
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
    [Description("Shares of the sky, ordered from its clearest place to its darkest, between which the lanes grow from none to full"), Range(0d, 1d)]
    public Vector2 DustBand { get; init; } = new(0.17f, 0.98f);
    [Range(0d, double.PositiveInfinity)] public Vector3 Extinction { get; init; } = new(0.8f, 1f, 1.3f);
    [Range(0d, double.PositiveInfinity), Usual(0d, 6d)] public float NebulaPower { get; init; } = 2f;
    [Range(0f, 1f)] public float NebulaAlignment { get; init; } = 1f;
    [Range(0f, 1f)] public float DustAlignment { get; init; } = 1f;

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("Short sides the faintest stars drift each second")]
    public Vector2 Velocity {
        get {
            (double sine, double cosine) = double.SinCos(Heading.Radians);
            return Speed * float.Exp2(Parallax * (1 - Stars.Levels)) * new Vector2((float)cosine, (float)sine);
        }
    }

    public bool UsesNebulaNoise => Glowing || (Dust > 0f && DustNoise.IsNone);

    private bool Glowing => NebulaExposure.IsSome && NebulaDensity > 0f;
    private bool Dark => Stars.IsEmpty && !Glowing && SkyExposure is 0f;
    private Option<Coverage> EmissionMask => Glowing ? NebulaCoverage : default;
    private Option<Coverage> AbsorptionMask => Dust > 0f && (Glowing || !Stars.IsEmpty) ? DustCoverage : default;

    public EffectNeeds Needs
        => Dark ? EffectNeeds.None
            : (EmissionMask.ToSeq() + AbsorptionMask.ToSeq()).Fold(
                Stars.Timed(Clock) + Clusters.Map(held => held.Places.Timed(Clock)).IfNone(EffectNeeds.None)
                    + ((!Stars.IsEmpty && (Twinkle * TwinkleRate is not 0f || Speed is not 0f || Flight is not 0f))
                        || (Glowing && Nebula.Animated) || (Dust > 0f && DustNoise.IfNone(Nebula).Animated) ? Clock.Needs : EffectNeeds.None),
                static (needs, mask) => needs + mask.Needs);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Dark ? Option<EffectResult>.None
            : from shared in Fault.Unless(Halo + Spikes <= 1f, ImagingReason.Range, (Halo, Spikes))
              from colors in StarColors.Match(Some: context.Ramp, None: () => Spectrum.Glow(context.Working, Warm))
              from noise in UsesNebulaNoise ? Nebula.Validated() : Nebula
              from dust in (Dust > 0f ? DustNoise : default).Traverse(static source => source.Validated()).As()
              from nebulaMask in EmissionMask.Traverse(coverage => coverage.Plane(input, context)).As()
              from dustMask in AbsorptionMask.Traverse(coverage => coverage.Plane(input, context)).As()
              from clouds in context.Ramp(NebulaColors)
              from opening in Instrument.Traverse(static held => held.Valid).As()
              let time = Clock.At(context).Held
              let elapsed = (float)time.TotalSeconds
              from placed in context.Populated(input, Stars with { Brightness = Stars.Brightness.Map(stops => stops + StarExposure) }, Clusters, time, reach: 0f)
              let stars = placed with {
                  Elements = placed.Elements with { Travel = placed.Elements.Travel + Velocity * elapsed, Parallax = Parallax, Zoom = Flight is 0f ? Option<float>.None : Flight * elapsed },
              }
              let field = new ProceduralField.Starfield(
                  this, stars, colors, clouds, nebulaMask.Flatten(), dustMask.Flatten())
              select Some<EffectResult>(new EffectResult.Layer(context.Field(field).Converted(ColorEncoding.Linear(context.Working), context.Encoding)) {
                  AddsLight = true, Backdrop = SkyExposure is 0f ? None : Some(input.Exposed(SkyExposure)),
              });

    [Description("Farthest the light of a level's brightest star shows from its place")]
    public double Reach(PointScatter stars, int level, double pixel) {
        double size = stars.Largest(level);
        double light = double.Tau * size * size * stars.Brightest(level);
        double width = double.Hypot(size, pixel);
        double lit = Points * 0.5d * double.Pi * SpikeLength * double.Sqrt(double.Tau) * SpikeWidth * size;
        double core = width * double.Sqrt(2d * double.Log(Above((1d - Halo - Spikes) / (double.Tau * width * width)))) + pixel;
        double halo = HaloRadius * double.Sqrt(double.Pow(Above(Halo * (HaloFalloff - 1d) / (double.Pi * HaloRadius * HaloRadius)), 1d / HaloFalloff) - 1d);
        double spike = lit > 0d ? SpikeLength * double.Sqrt(Above(Spikes / lit) - 1d) : 0d;
        return Instrument.Map(held => double.Min(held.Field / View, held.Fringe * double.Sqrt(light / Floor)) + pixel).IfNone(double.Max(core, double.Max(halo, spike)));

        double Above(double height) => double.Max(1d, light * height / Floor);
    }
}
