using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Resampling(Sampling Sampling, WrapMode Wrap) {
    public static Resampling Default { get; } = new(Sampling.Linear, WrapMode.Mirror);

    public (WrapMode Across, WrapMode Down) Edges => (Wrap, Wrap);

    public EffectResult Displaced(Displacement field, Vector2 center) => new EffectResult.Movement(new CoordinateMap.Displacement(field, center, Sampling, Edges));
}

public sealed record Panorama : IEffect<Panorama>, IDomains<Panorama> {
    public static Seq<DomainRule<Panorama>> Domains { get; } = [
        DomainRule.Of(static (Panorama state) => state.Heading, static _ => Scale.Angle with { Usual = Some((-double.Pi, double.Pi)) }),
    ];

    public PanoramaProjection Output { get; init; } = new PanoramaProjection.Rectilinear();
    public Angle Heading { get; init; } = Angle.Zero;
    public Angle Elevation { get; init; } = Angle.Zero;
    public Angle Roll { get; init; } = Angle.Zero;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Panorama Default { get; } = new() { Heading = Angle.FromDegrees(5) };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where Output is not PanoramaProjection.Rectilinear || (Heading, Elevation, Roll) != (Angle.Zero, Angle.Zero, Angle.Zero)
            select (Camera: camera, Rendering: rendering))
            .Traverse(view => Output.Of(view.Rendering).Map(EffectResult (projection) => new EffectResult.Movement(CoordinateMap.Reprojection.Panorama(
                view.Camera, projection, new PanoramaView(Heading, Elevation, Roll), Resampling.Sampling, Resampling.Edges))))
            .As();
}

public closed record PanoramaProjection {
    public sealed record Rectilinear : PanoramaProjection;

    public sealed record Equirectangular : PanoramaProjection;

    public sealed record Cylindrical(float Height = 0f) : PanoramaProjection, IDomains<Cylindrical> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Cylindrical>> Domains { get; } = [DomainRule.Of(static (Cylindrical held) => held.Sweep, static _ => Scale.Angle.Above(0d))];
    }

    public sealed record Equidistant : PanoramaProjection, IDomains<Equidistant> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Equidistant>> Domains { get; } = [DomainRule.Of(static (Equidistant held) => held.Sweep, static _ => Scale.Angle.Above(0d))];
    }

    public sealed record Equisolid(float FullTurn = 2f * 10.5f / 12f) : PanoramaProjection {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record MirrorBall : PanoramaProjection;

    public sealed record Stereographic : PanoramaProjection, IDomains<Stereographic> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Stereographic>> Domains { get; } = [DomainRule.Of(static (Stereographic held) => held.Sweep, static _ => Scale.Angle.Within(0d, double.Tau))];
    }

    public sealed record Panini([property: Range(0f, float.MaxValue)] float Distance = 1f, float Compression = 0f) : PanoramaProjection, IDomains<Panini> {
        public Angle Field { get; init; } = Angle.FromDegrees(60);

        public static Seq<DomainRule<Panini>> Domains { get; } = [DomainRule.Of(static (Panini held) => held.Field, static _ => Scale.Angle.Within(0d, double.Tau))];
    }

    public Fin<Projection> Of(Projection.Rectilinear rendering)
        => this switch {
            Rectilinear => rendering,
            Equirectangular => new Projection.Equirectangular(rendering.Extent),
            Cylindrical cylindrical => ViewWindow.Centered((float)cylindrical.Sweep.Radians, rendering.Extent)
                .Bind(window => window.Raised(cylindrical.Height))
                .Map(Projection (window) => new Projection.Cylindrical(rendering.Extent, window)),
            Equidistant equidistant => Projection.Equidistant.Validated(rendering.Extent, equidistant.Sweep).Map(static Projection (projection) => projection),
            Equisolid equisolid => Projection.Equisolid.Validated(
                    rendering.Extent, equisolid.Sweep, equisolid.FullTurn * Projection.Equisolid.MirrorBall(rendering.Extent).FocalRatio)
                .Map(static Projection (projection) => projection),
            MirrorBall => Projection.Equisolid.MirrorBall(rendering.Extent),
            Stereographic stereographic => Projection.Stereographic.Validated(rendering.Extent, stereographic.Sweep).Map(static Projection (projection) => projection),
            Panini panini => Projection.Panini.Validated(rendering.Extent, panini.Field, panini.Distance, panini.Compression).Map(static Projection (projection) => projection),
        };
}

public sealed record Twirl(float Falloff = 1f, int Arms = 0) : IEffect<Twirl>, IDomains<Twirl> {
    public static Seq<DomainRule<Twirl>> Domains { get; } = [
        DomainRule.Of(static (Twirl state) => state.Angle, static _ => Scale.Angle with { Usual = Some((-double.Tau, double.Tau)) }),
    ];

    public Angle Angle { get; init; } = Angle.FromDegrees(60);
    public Angle ArmOffset { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Twirl Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Angle.Radians switch {
            0f => Option<EffectResult>.None,
            _ when (float)Radius is 0f => Option<EffectResult>.None,
            var turn => Some(Resampling.Displaced(new Displacement.Twirl(turn, Radius, Falloff, Arms, (float)ArmOffset.Radians), Center)),
        };
}

public sealed record Bulge(float Amount = 0.35f) : IEffect<Bulge>, IDomains<Bulge> {
    public static Seq<DomainRule<Bulge>> Domains { get; } = [
        DomainRule.Of(static (Bulge state) => state.Amount, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public BulgeMode Mode { get; init; } = BulgeMode.Round;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Bulge Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Amount switch {
            0f => Option<EffectResult>.None,
            _ when (float)Radius is 0f => Option<EffectResult>.None,
            _ => Some(Resampling.Displaced(new Displacement.Bulge(Amount, Mode.Axes, Radius), Center)),
        };
}

[SmartEnum<string>]
public sealed partial class BulgeMode {
    public static readonly BulgeMode Round = new("round", Vector2.One);
    public static readonly BulgeMode Horizontal = new("horizontal", Vector2.UnitX);
    public static readonly BulgeMode Vertical = new("vertical", Vector2.UnitY);

    public Vector2 Axes { get; }
}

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

public sealed record Turbulence(
    [property: Description("Rise in short sides per second")] float Rate = 0.35f,
    [property: Description("Change of the noise field per second")] float Evolution = 0.35f, int Seed = 0) : IEffect<Turbulence>, IDomains<Turbulence> {
    public static Seq<DomainRule<Turbulence>> Domains { get; } = [
        DomainRule.Of(static (Turbulence state) => state.Rate, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    [Description("Width of a cell")]
    public ShortSideLength ScaleX { get; init; } = ShortSideLength.Create(0.05f);
    [Description("Height of a cell")]
    public ShortSideLength ScaleY { get; init; } = ShortSideLength.Create(0.022f);
    [Description("Horizontal and vertical displacement in short sides")]
    public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Turbulence Default { get; } = new();

    public static EffectLook<Turbulence> HeatHaze { get; } = new(nameof(HeatHaze), Default) { Where = CoverageSource.Ramp.Default };

    public static Turbulence Underwater { get; } = new(Rate: 0.045f, Evolution: 0.24f) {
        Amount = new Vector2(1f, 0.85f) * 0.015f, ScaleX = ShortSideLength.Create(0.23f), ScaleY = ShortSideLength.Create(0.11f),
    };

    public static Turbulence OldGlass { get; } = new(Rate: 0f, Evolution: 0f) {
        Amount = new Vector2(1f, 0.55f) * 0.009f, ScaleX = ShortSideLength.Create(0.038f), ScaleY = ShortSideLength.Create(0.21f),
    };

    public EffectNeeds Needs => Amount == Vector2.Zero || this is { Rate: 0f, Evolution: 0f } ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Amount == Vector2.Zero ? Option<EffectResult>.None
            :
                from noise in new NoiseSource(Basis, ScaleX, ScaleY, DriftX: 0f, DriftY: Rate, Evolution: Evolution).Validated()
                select Some(Resampling.Displaced(new Displacement.Turbulence(
                    noise, Amount, Clock.At(context).Held.TotalSeconds, HashSeed.Of(NoiseSequence.Turbulence, Seed)), UnitPoint.Center.Vector));
}

public closed record MapDisplacement : IEffect<MapDisplacement> {
    public sealed record Displaced(MapReading Reading) : MapDisplacement {
        public Option<string> Source { get; init; }
        public Coverage Field { get; init; } = Coverage.Whole;
        public Vector2 Amount { get; init; }
        public Angle Rotation { get; init; } = Angle.Zero;
        public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
        public Option<ShortSideLength> TileSize { get; init; }
    }

    public sealed record Coordinates(string Source) : MapDisplacement;

    public Resampling Resampling { get; init; } = Resampling.Default;

    public static MapDisplacement Default { get; } = new Displaced(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public EffectNeeds Needs
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => EffectNeeds.None,
            Coordinates coordinates => new() { Images = [coordinates.Source] },
            Displaced displaced => displaced.Source.Match(Some: static path => new EffectNeeds { Images = [path] }, None: () => displaced.Field.Needs),
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => Option<EffectResult>.None,
            Displaced displaced =>
                from map in displaced.Source.Traverse(context.Image).As()
                from field in map.IsSome ? Option<PixelPass>.None : displaced.Field.Plane(input, context)
                let source = field.Map(PixelPass (plane) => new PixelPass.Filtered(plane, new ImageFilter.Scale(context.Extent, Sampling.Linear))).IfNone(input)
                select Some<EffectResult>(new EffectResult.Movement(displaced.Reading.Coordinates(
                    source, context.Extent, map, displaced.TileSize, displaced.Softness, displaced.Amount, (float)displaced.Rotation.Radians,
                    context.Working, (float)context.Exposure, Resampling.Sampling, Resampling.Wrap))),
            Coordinates { Source: var source } => context.Image(source).Map(frame => Some<EffectResult>(new EffectResult.Movement(
                new CoordinateMap.STMap(PixelPass.Of(frame.As(new PixelContent.Values())), Resampling.Sampling, Resampling.Edges)))),
        };
}

public sealed record Glass(
    float Strength = 0.06f,
    [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float RefractiveIndex = 1.5f,
    [property: Description("Fractional change of refraction between green and either end of the spectrum")] float Dispersion = 0f, int Seed = 0) : IEffect<Glass>, IDomains<Glass> {
    public static Seq<DomainRule<Glass>> Domains { get; } = [
        DomainRule.Of(static (Glass state) => state.Strength, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    public GlassSurface Texture { get; init; } = GlassSurface.Raindrops.Default;
    public ShortSideLength Pitch { get; init; } = ShortSideLength.Create(0.085f);
    public ShortSideLength Smoothness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d));
    public Option<Iris> Aperture { get; init; }
    public Option<ShortSideLength> Blur { get; init; } = Some(ShortSideLength.Create(PixelExtent.Reference.Share(1.2d)));
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Glass Default { get; } = new();
    public static EffectLook<Glass> WetGlass { get; } = new(nameof(WetGlass), Default with {
        Aperture = Some(Defocus.Default.Aperture),
        Blur = Some(Defocus.Default.Radius.Value),
    }) { Where = Coverage.Banks };

    public EffectNeeds Needs
        => Texture is GlassSurface.Raindrops { Elements.IsEmpty: false } rain
            ? rain.Fall is 0f ? rain.Elements.Timed(Clock) : rain.Elements.Needs + Clock.Needs
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Texture switch {
            GlassSurface.Raindrops { Elements.IsEmpty: true } => Option<EffectResult>.None,
            not GlassSurface.Raindrops when Strength is 0f && Blur.IsNone => Option<EffectResult>.None,
            _ when (float)Pitch is 0f => Fault.Of(ImagingReason.Range, Pitch),
            _ when RefractiveIndex is not (> 0f and < float.PositiveInfinity) || !float.IsFinite(Dispersion) => Fault.Of(ImagingReason.Range, (RefractiveIndex, Dispersion)),
            GlassSurface.Raindrops or GlassSurface.Blocks or GlassSurface.Canvas or GlassSurface.Frosted or GlassSurface.TinyLens =>
                from drops in Texture is GlassSurface.Raindrops rain
                    ? context.Scattered(input, rain.Elements with { Seed = rain.Elements.Seed ^ Seed }, NoiseSequence.Glass, Clock.At(context).Held,
                            reach: rain.Trails > 0f ? rain.Length : 1f)
                        .Map(placed => {
                            (double sine, double cosine) = double.SinCos(rain.Direction.Radians);
                            return Some(placed with { Travel = new Vector2((float)cosine, (float)-sine) * (rain.Fall * (float)placed.Time) });
                        })
                    : Option<PointScatter>.None
                let surface = context.Field(new ProceduralField.Surface(Texture, Pitch, HashSeed.Of(NoiseSequence.Glass, Seed), drops))
                let sigma = Smoothness.Pixels(context.Extent)
                let pitch = drops.Map(static placed => placed.Size.Value).IfNone((float)Pitch) * context.Extent.ShortSide
                let gain = Matrix3x2.CreateScale(-Strength * pitch * context.Extent.ShortSide / 8f)
                from light in Blur.Map(length => length.Pixels(context.Extent)).IfNone(0d) switch {
                    0d => input,
                    var radius => Aperture.Match(
                        Some: iris => Bokeh.Uniform(input, context.Extent, iris, 0d, new VaryingNumber((float)radius), Resampling.Wrap),
                        None: () => new PixelPass.Filtered(input, new ImageFilter.Gaussian(radius, Resampling.Wrap))),
                }
                select Some<EffectResult>(new EffectResult.Movement(new CoordinateMap.Gradient(
                    sigma > 0d ? new PixelPass.Filtered(surface, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : surface,
                    gain, Some(surface), Resampling.Sampling, Resampling.Edges) {
                    Light = Some(light), Refraction = 1f - 1f / RefractiveIndex, Dispersion = Dispersion,
                })),
        };
}

public sealed record Kaleidoscope([property: Range(1, int.MaxValue)] int Mirrors = 3, [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<Kaleidoscope>, IDomains<Kaleidoscope> {
    public static Seq<DomainRule<Kaleidoscope>> Domains { get; } = [
        DomainRule.Of(static (Kaleidoscope state) => state.Mirrors, static _ => Scale.Count.Above(1d) with { Usual = Some((2d, 12d)) }),
    ];

    public Angle Rotation { get; init; } = Angle.FromDegrees(90);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Kaleidoscope Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Displacement.Kaleidoscope.Validated(Mirrors, (float)Rotation.Radians, Zoom).Map(mirrors => Some(Resampling.Displaced(mirrors, Center)));
}

public sealed record PolarCoordinates : IEffect<PolarCoordinates> {
    public PolarConversion Conversion { get; init; } = PolarConversion.RectangularToPolar;
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    [Description("Angle over which the two edges of the source meet")]
    public Angle Feather { get; init; } = Angle.FromDegrees(12);

    public static PolarCoordinates Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(new EffectResult.Movement(new CoordinateMap.Polar(Conversion.Inverse, Center, Resampling.Sampling,
            Conversion.Inverse && Resampling.Wrap == WrapMode.Mirror ? (WrapMode.Periodic, Resampling.Wrap) : Resampling.Edges) { Feather = Feather }));
}

[SmartEnum<string>]
public sealed partial class PolarConversion {
    public static readonly PolarConversion RectangularToPolar = new("rectangular-to-polar", inverse: true);
    public static readonly PolarConversion PolarToRectangular = new("polar-to-rectangular", inverse: false);

    public bool Inverse { get; }
}

public sealed record AffineTransform([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<AffineTransform>, IDomains<AffineTransform> {
    public Vector2 Offset { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Vector2 Stretch { get; init; } = Vector2.One;
    public Angle SkewX { get; init; } = Angle.Zero;
    public Angle SkewY { get; init; } = Angle.Zero;
    public UnitPoint Pivot { get; init; } = UnitPoint.Center;
    public Vector2 Travel { get; init; } = Vector2.Zero;
    public Angle Turn { get; init; } = Angle.Zero;
    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static AffineTransform Default { get; } = new() { Rotation = Angle.FromDegrees(3), Stretch = new Vector2(1.08f) };

    public static Seq<DomainRule<AffineTransform>> Domains { get; } = Seq<Expression<Func<AffineTransform, Angle>>>(static held => held.SkewX, static held => held.SkewY)
        .Map(static skew => DomainRule.Of(skew, static _ => Scale.Angle.Within(-double.Pi / 2d, double.Pi / 2d)))
        .Add(DomainRule.Of(static (AffineTransform state) => state.Zoom, static _ => Scale.Free.Above(float.Epsilon) with { Usual = Some((0.5d, 2d)) }))
        .Strict();

    public EffectNeeds Needs => Motion.Shake is { Still: true } or { Rate: 0f, Sway: 0f } ? EffectNeeds.None : Motion.Shake.Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from path in (
                   Pose.Validated(Travel * context.Extent.ShortSide, (float)Turn.Radians, new Vector2(Zoom), Vector2.Zero, context.Extent.Point(Pivot.Vector)),
                   Pose.Validated(
                       Offset * context.Extent.ShortSide, (float)Rotation.Radians, Stretch, new Vector2((float)SkewX.Radians, (float)SkewY.Radians),
                       context.Extent.Point(Pivot.Vector)))
               .Apply((motion, placed) => Motion.Path(motion, placed.Inverse, Resampling, context))
               .As()
               .Flatten()
           let radius = (Vector2.Max(Pivot.Vector, Vector2.One - Pivot.Vector) * new Vector2(context.Extent.Width, context.Extent.Height)).Length()
           let sweep = Travel.Length() * context.Extent.ShortSide + radius * (double.Abs(Turn.Radians) + double.Abs(double.Log(Zoom)))
           let shake = Motion.Shake
           let drift = shake.Amplitude.Length() * context.Extent.ShortSide + radius * (double.Abs(shake.Rotation.Radians) + double.Abs(double.Log(shake.Zoom)))
           let rate = float.Lerp(shake.Sway, shake.Rate, shake.Tremor)
           let distance = sweep + drift * double.Tau * double.Abs(rate * Motion.Shutter.TotalSeconds)
           let samples = int.Max(1, int.Min(context.Samples, int.CreateSaturating(double.Ceiling(distance / 2d))))
           let exposure = (
                   (Travel, Turn, Zoom) != (Vector2.Zero, Angle.Zero, 1f),
                   (Offset, Rotation, Stretch, SkewX, SkewY) != (Vector2.Zero, Angle.Zero, Vector2.One, Angle.Zero, Angle.Zero),
                   Motion.Shake.Still,
                   Motion.Shutter == NodaTime.Duration.Zero) switch {
                       (false, false, true, _) => Option<Seq<WarpSample>>.None,
                       (true, _, _, _) or (false, _, false, false) => Some(CoordinateMap.Integrated((context with { Samples = samples }).Integration, path)),
                       (false, true, true, _) or (false, _, false, true) => Some(Seq(path(0.5d))),
                   }
           select exposure.Map(EffectResult (held) => new EffectResult.Movement(held));
}

public sealed record CameraShake : IEffect<CameraShake>, IDomains<CameraShake> {
    public static Seq<DomainRule<CameraShake>> Domains { get; } = [
        DomainRule.Of(static (CameraShake state) => state.Motion.Shake.Rate, static _ => Scale.Free with { Usual = Some((0d, 20d)) }),
    ];

    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CameraShake Default { get; } = new() {
        Motion = new ShutterMotion { Shake = new Shake { Amplitude = new Vector2(0.003f), Rotation = Angle.FromDegrees(0.15) } },
    };

    private AffineTransform Transform => new() { Motion = Motion, Resampling = Resampling };

    public EffectNeeds Needs => Transform.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => Transform.Pass(input, context);
}

public sealed record ShutterMotion(float Position = 0.5f) {
    public Shake Shake { get; init; } = Shake.Default;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.Zero;
    [Description("Share of the exposure spent opening and closing the shutter, from a box to a triangle")]
    public Fraction Taper { get; init; } = Fraction.MinValue;

    public static ShutterMotion Default { get; } = new();

    internal Fin<Func<double, WarpSample>> Path(Pose motion, Matrix3x2 placed, Resampling resampling, EffectContext context)
        => (Shake.Still switch {
            true => Fin.Succ(CoordinateMap (float share) => new CoordinateMap.Planar(motion.Partial(share).Inverse * placed, resampling.Sampling, resampling.Edges)),
            false =>
                from shake in PoseShake.Validated(
                    Shake.Rate, Shake.Amplitude, (float)Shake.Rotation.Radians, Shake.Zoom, Shake.Octaves, HashSeed.Of(NoiseSequence.CameraShake, Shake.Seed),
                    Shake.Sway, Shake.Tremor, Shake.Coupling)
                let start = (float)Shake.Clock.At(context).Held.TotalSeconds
                let shutter = (float)Shutter.TotalSeconds
                select new Func<float, CoordinateMap>(share => new CoordinateMap.Shaken(
                    shake, start + shutter * share, motion.Partial(share).Inverse, placed, resampling.Sampling, resampling.Edges)),
        })
            .Map(Func<double, WarpSample> (map) => time => new WarpSample(map((float)time - Position),
                Vector4.One * (Taper == Fraction.MinValue ? 1f : float.Min(1f, 2f * (float)double.Min(time, 1d - time) / Taper))));
}

public sealed record Shake([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f, float Rate = 5f, int Seed = 0) {
    [Description("Slow changes of direction per second")]
    public float Sway { get; init; } = 0.8f;
    [Description("Share of motion at the faster rate")]
    [Range(0f, 1f)]
    public float Tremor { get; init; } = 0.25f;
    [Description("Share of roll following horizontal sway")]
    [Range(0f, 1f)]
    public float Coupling { get; init; } = 0.5f;
    public Vector2 Amplitude { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Octaves Octaves { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public static Shake Default { get; } = new();

    public bool Still => (Amplitude, Rotation, Zoom) == (Default.Amplitude, Default.Rotation, Default.Zoom);
}

public sealed record CornerPin([property: Description("Pulls these points out to the frame's corners")] bool Inverse = false) : IEffect<CornerPin> {
    private static readonly (UnitPoint TopLeft, UnitPoint TopRight, UnitPoint BottomRight, UnitPoint BottomLeft) s_frame = (
        UnitPoint.Start, new(Fraction.MaxValue, Fraction.MinValue), new(Fraction.MaxValue, Fraction.MaxValue), new(Fraction.MinValue, Fraction.MaxValue));

    public UnitPoint TopLeft { get; init; } = s_frame.TopLeft;
    public UnitPoint TopRight { get; init; } = s_frame.TopRight;
    public UnitPoint BottomRight { get; init; } = s_frame.BottomRight;
    public UnitPoint BottomLeft { get; init; } = s_frame.BottomLeft;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CornerPin Default { get; } = new(Inverse: true) {
        TopLeft = new(Fraction.Clamped(0.055f), Fraction.MinValue),
        TopRight = new(Fraction.Clamped(0.945f), Fraction.MinValue),
    };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from quad in FrameQuad.Validated(
               context.Extent.Point(TopLeft.Vector), context.Extent.Point(TopRight.Vector), context.Extent.Point(BottomRight.Vector), context.Extent.Point(BottomLeft.Vector))
           let pinned = ((TopLeft, TopRight, BottomRight, BottomLeft) == s_frame, Inverse) switch {
               (true, _) => Option<CoordinateMap.Planar>.None,
               (false, false) => Some(CoordinateMap.Planar.Pinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
               (false, true) => Some(CoordinateMap.Planar.Unpinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
           }
           select pinned.Map(EffectResult (map) => new EffectResult.Movement(map));
}
