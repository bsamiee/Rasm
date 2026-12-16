using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Resampling(Sampling Sampling, WrapMode Wrap) {
    public static Resampling Default { get; } = new(Sampling.Linear, WrapMode.Black);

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

    public static Panorama Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this with { Resampling = Default.Resampling } != Default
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

    public Angle Angle { get; init; } = Angle.Zero;
    public Angle ArmOffset { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Periodic };

    public static Twirl Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Angle.Radians switch {
            0f => Option<EffectResult>.None,
            _ when (float)Radius is 0f => Option<EffectResult>.None,
            var turn => Some(Resampling.Displaced(new Displacement.Twirl(turn, Radius, Falloff, Arms, (float)ArmOffset.Radians), Center)),
        };
}

public sealed record Bulge(float Amount = 0f) : IEffect<Bulge>, IDomains<Bulge> {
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

public sealed record WaveWarp([property: Range(1, int.MaxValue)] int Count = 5, float MinAmplitude = 5f / 35f, float MaxAmplitude = 1f, float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp>, IDomains<WaveWarp> {
    public static Seq<DomainRule<WaveWarp>> Domains { get; } = [
        DomainRule.Of(static (WaveWarp state) => state.MaxAmplitude, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    public WaveFront Front { get; init; } = WaveFront.Linear;
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));
    public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(120d));
    public Vector2 Amount { get; init; } = Vector2.Zero;
    public Angle Direction { get; init; } = Angle.Zero;
    public Angle Spread { get; init; } = Angle.Zero;
    public Angle Phase { get; init; } = Angle.Zero;
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public Vector2 Center { get; init; } = new(0.5f);
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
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
                    (float)Phase.Revolutions - Rate * (float)Hold.Held(Clock.At(context)).TotalSeconds,
                    Front.Ring.Map(turn => (turn, Radius)),
                    HashSeed.Of(NoiseSequence.WaveWarp, Seed))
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

public sealed record Turbulence(float Rate = 0.35f, int Seed = 0) : IEffect<Turbulence>, IDomains<Turbulence> {
    public static Seq<DomainRule<Turbulence>> Domains { get; } = [
        DomainRule.Of(static (Turbulence state) => state.Rate, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength ScaleX { get; init; } = ShortSideLength.Create(0.05f);
    public ShortSideLength ScaleY { get; init; } = ShortSideLength.Create(0.022f);
    public Vector2 Amount { get; init; } = new Vector2(1f, 0.35f) * 0.004f;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public static Turbulence Default { get; } = new();

    private bool Still => Amount == Vector2.Zero;

    public EffectNeeds Needs => Still || Rate is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Still ? Option<EffectResult>.None
            : from noise in new NoiseSource(Basis, ScaleX, ScaleY, DriftX: 0f, DriftY: Rate, Evolution: Rate).Validated()
              select Some(Resampling.Displaced(new Displacement.Turbulence(
                  noise, Amount, Hold.Held(Clock.At(context)).TotalSeconds, HashSeed.Of(NoiseSequence.Turbulence, Seed)), UnitPoint.Center.Vector));
}

public closed record MapDisplacement : IEffect<MapDisplacement> {
    public sealed record Displaced(MapReading Reading) : MapDisplacement {
        public Option<string> Source { get; init; }
        public Vector2 Amount { get; init; } = Vector2.Zero;
        public Angle Rotation { get; init; } = Angle.Zero;
        public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
        public Option<ShortSideLength> TileSize { get; init; }
    }

    public sealed record Coordinates(string Source) : MapDisplacement;

    public Resampling Resampling { get; init; } = Resampling.Default;

    public static MapDisplacement Default { get; } = new Displaced(MapReading.Gradient);

    public EffectNeeds Needs
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => EffectNeeds.None,
            Coordinates coordinates => new() { Images = [coordinates.Source] },
            Displaced displaced => new() { Images = displaced.Source.ToSeq() },
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Displaced { Amount: { X: 0f, Y: 0f } } => Option<EffectResult>.None,
            Displaced displaced => displaced.Source.Traverse(context.Image).As().Map(map => Some<EffectResult>(new EffectResult.Movement(displaced.Reading.Coordinates(
                input, context.Extent, map, displaced.TileSize, displaced.Softness, displaced.Amount, (float)displaced.Rotation.Radians, context.Working, (float)context.Exposure,
                Resampling.Sampling, Resampling.Wrap)))),
            Coordinates { Source: var source } => context.Image(source).Map(frame => Some<EffectResult>(new EffectResult.Movement(
                new CoordinateMap.STMap(PixelPass.Of(frame.As(new PixelContent.Values())), Resampling.Sampling, Resampling.Edges)))),
        };
}

public sealed record Glass(float Strength = 0f, int Seed = 0) : IEffect<Glass>, IDomains<Glass> {
    public static Seq<DomainRule<Glass>> Domains { get; } = [
        DomainRule.Of(static (Glass state) => state.Strength, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    public GlassSurface Texture { get; init; } = new GlassSurface.Raindrops(0.5f, 0.5f, 0.5f, 0.05f, 2f, 0.3f, Angle.FromDegrees(-90), 0f);
    public ShortSideLength Pitch { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(960d / 3.8d));
    public ShortSideLength Smoothness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Option<ShortSideLength> Blur { get; init; } = Some(ShortSideLength.Create(PixelExtent.Reference.Share(14.6d)));
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Glass Default { get; } = new();

    public EffectNeeds Needs => Texture is GlassSurface.Raindrops { Density: not 0f, Fall: not 0f } ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch { { Texture: GlassSurface.Raindrops { Density: 0f } } or { Texture: not GlassSurface.Raindrops, Strength: 0f, Blur.IsNone: true } => Option<EffectResult>.None,
            _ when (float)Pitch is 0f => Fault.Of(ImagingReason.Range, Pitch),
            _ => Some<EffectResult>(Texture.Pass(
                input, context.Extent, Pitch, Strength, Smoothness, Blur, (float)Hold.Held(Clock.At(context)).TotalSeconds, HashSeed.Of(NoiseSequence.Glass, Seed),
                Resampling.Sampling, Resampling.Wrap)),
        };
}

public sealed record Kaleidoscope([property: Range(1, int.MaxValue)] int Mirrors = 3, [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<Kaleidoscope>, IDomains<Kaleidoscope> {
    public static Seq<DomainRule<Kaleidoscope>> Domains { get; } = [
        DomainRule.Of(static (Kaleidoscope state) => state.Mirrors, static _ => Scale.Count.Above(1d) with { Usual = Some((2d, 12d)) }),
    ];

    public Angle Rotation { get; init; } = Angle.FromDegrees(90);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Mirror };

    public static Kaleidoscope Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Displacement.Kaleidoscope.Validated(Mirrors, (float)Rotation.Radians, Zoom).Map(mirrors => Some(Resampling.Displaced(mirrors, Center)));
}

public sealed record PolarCoordinates : IEffect<PolarCoordinates> {
    public PolarConversion Conversion { get; init; } = PolarConversion.RectangularToPolar;
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static PolarCoordinates Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(new EffectResult.Movement(new CoordinateMap.Polar(Conversion.Inverse, Center, Resampling.Sampling, Resampling.Edges)));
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

    public static AffineTransform Default { get; } = new();

    public static Seq<DomainRule<AffineTransform>> Domains { get; } = Seq<Expression<Func<AffineTransform, Angle>>>(static held => held.SkewX, static held => held.SkewY)
        .Map(static skew => DomainRule.Of(skew, static _ => Scale.Angle.Within(-double.Pi / 2d, double.Pi / 2d)))
        .Add(DomainRule.Of(static (AffineTransform state) => state.Zoom, static _ => Scale.Free.Above(float.Epsilon) with { Usual = Some((0.5d, 2d)) }))
        .Strict();

    public EffectNeeds Needs
        => Motion.Shake switch { { Still: true } or { Rate: 0f } => EffectNeeds.None,
            { Clock: var clock } => clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from path in (
                   Pose.Validated(Travel * context.Extent.ShortSide, (float)Turn.Radians, new Vector2(Zoom), Vector2.Zero, context.Extent.Point(Pivot.Vector)),
                   Pose.Validated(
                       Offset * context.Extent.ShortSide, (float)Rotation.Radians, Stretch, new Vector2((float)SkewX.Radians, (float)SkewY.Radians),
                       context.Extent.Point(Pivot.Vector)))
               .Apply((motion, placed) => Motion.Path(motion, placed.Inverse, Resampling, context))
               .As()
               .Flatten()
           let samples = (
                   (Travel, Turn, Zoom) != (Default.Travel, Default.Turn, Default.Zoom),
                   (Offset, Rotation, Stretch, SkewX, SkewY) != (Default.Offset, Default.Rotation, Default.Stretch, Default.SkewX, Default.SkewY),
                   Motion.Shake.Still,
                   Motion.Shutter == NodaTime.Duration.Zero) switch {
                       (false, false, true, _) => Option<Seq<WarpSample>>.None,
                       (true, _, _, _) or (false, _, false, false) => Some(CoordinateMap.Integrated(context.Integration, path)),
                       (false, true, true, _) or (false, _, false, true) => Some(Seq(path(0d))),
                   }
           select samples.Map(EffectResult (held) => new EffectResult.Movement(held));
}

public sealed record CameraShake : IEffect<CameraShake>, IDomains<CameraShake> {
    public static Seq<DomainRule<CameraShake>> Domains { get; } = [
        DomainRule.Of(static (CameraShake state) => state.Motion.Shake.Rate, static _ => Scale.Free with { Usual = Some((0d, 20d)) }),
    ];

    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Periodic };

    public static CameraShake Default { get; } = new();

    private AffineTransform Transform => AffineTransform.Default with { Motion = Motion, Resampling = Resampling };

    public EffectNeeds Needs => Transform.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => Transform.Pass(input, context);
}

public sealed record ShutterMotion(float Position = 0.5f) {
    public Shake Shake { get; init; } = Shake.Default;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.Zero;

    public static ShutterMotion Default { get; } = new();

    internal Fin<Func<double, WarpSample>> Path(Pose motion, Matrix3x2 placed, Resampling resampling, EffectContext context)
        => (Shake.Still switch {
            true => Fin.Succ(CoordinateMap (float share) => new CoordinateMap.Planar(motion.Partial(share).Inverse * placed, resampling.Sampling, resampling.Edges)),
            false => from shake in PoseShake.Validated(
                         Shake.Rate, Shake.Amplitude, (float)Shake.Rotation.Radians, Shake.Zoom, Shake.Octaves, HashSeed.Of(NoiseSequence.CameraShake, Shake.Seed))
                     let start = (float)Shake.Hold.Held(Shake.Clock.At(context)).TotalSeconds
                     let shutter = (float)Shutter.TotalSeconds
                     select new Func<float, CoordinateMap>(share => new CoordinateMap.Shaken(
                         shake, start + shutter * share, motion.Partial(share).Inverse, placed, resampling.Sampling, resampling.Edges)),
        })
            .Map(Func<double, WarpSample> (map) => time => new WarpSample(map((float)time - Position), Vector4.One));
}

public sealed record Shake([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f, float Rate = 5f, int Seed = 0) {
    public Vector2 Amplitude { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Octaves Octaves { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    public static Shake Default { get; } = new();

    public bool Still => (Amplitude, Rotation, Zoom) == (Default.Amplitude, Default.Rotation, Default.Zoom);
}

public sealed record CornerPin([property: Description("Pulls these points out to the frame's corners")] bool Inverse = false) : IEffect<CornerPin> {
    public UnitPoint TopLeft { get; init; } = UnitPoint.Start;
    public UnitPoint TopRight { get; init; } = new(Fraction.MaxValue, Fraction.MinValue);
    public UnitPoint BottomRight { get; init; } = new(Fraction.MaxValue, Fraction.MaxValue);
    public UnitPoint BottomLeft { get; init; } = new(Fraction.MinValue, Fraction.MaxValue);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CornerPin Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from quad in FrameQuad.Validated(
               context.Extent.Point(TopLeft.Vector), context.Extent.Point(TopRight.Vector), context.Extent.Point(BottomRight.Vector), context.Extent.Point(BottomLeft.Vector))
           let pinned = ((TopLeft, TopRight, BottomRight, BottomLeft) == (Default.TopLeft, Default.TopRight, Default.BottomRight, Default.BottomLeft), Inverse) switch {
               (true, _) => Option<CoordinateMap.Planar>.None,
               (false, false) => Some(CoordinateMap.Planar.Pinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
               (false, true) => Some(CoordinateMap.Planar.Unpinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
           }
           select pinned.Map(EffectResult (map) => new EffectResult.Movement(map));
}
