using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FlareSource {
    public sealed record Point(Vector2 At) : FlareSource;

    public sealed record Sun : FlareSource;

    public sealed record Light(Guid Id) : FlareSource;

    public static FlareSource Default { get; } = new Point(new Vector2(0.5f));

    public static ShortSideLength Radius { get; } = ShortSideLength.Across(0.03f, PixelExtent.Reference).ThrowIfFail();

    public bool Occlusion { get; init; } = true;

    public EffectNeeds Needs
        => this switch {
            Point => EffectNeeds.None,
            Sun => new() { Guides = Occluders },
            Light { Id: var id } => new() { Guides = Occluders, Lights = [id] },
        };

    private Seq<GuideRole> Occluders => Occlusion ? [GuideRole.Depth] : [];

    public Fin<Option<(LightAnchor Anchor, Option<PixelPass> Depth)>> Located(EffectContext context)
        => (this switch {
            Point { At: var at } => Some<LightAnchor>(new LightAnchor.Screen(context.Extent.Point(at))),
            Sun => Lit(context).Map(lights => lights.Sun.Bind(direction => Projected(context, direction))),
            Light { Id: var id } => Lit(context).Map(lights => lights.Lights.Find(id).Bind(position => Projected(context, position))),
        }).Map(located =>
            from anchor in located
            from depth in Needs.Guides.IsEmpty ? Some(Option<PixelPass>.None) : context.Guide(GuideRole.Depth).Map(static guide => Some(guide))
            select (anchor, depth));

    private Fin<SceneLights> Lit(EffectContext context) => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this));

    private static Option<LightAnchor> Projected(EffectContext context, Vector4 target) => context.Camera.Map(LightAnchor (camera) => new LightAnchor.Projected(camera, target));
}

public sealed record LightRays(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Softness = 0.1f,
    float Jitter = 0f, int Seed = 0) : IEffect<LightRays> {
    public static LightRays Default { get; } = new();

    public FlareSource Source { get; init; } = FlareSource.Default;
    public ShortSideLength Size { get; init; } = ShortSideLength.Of(0.5d * double.Hypot(PixelExtent.Reference.Width, PixelExtent.Reference.Height), PixelExtent.Reference).ThrowIfFail();
    public Unicolour Tint { get; init; } = new(ColourSpace.Rgb, 1d);
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Source.Needs + Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Source.Located(context).Bind(located => located
            .Map(source => (source.Anchor, Rays: new PixelPass.Generated(context.Extent, new ProceduralField.Rays(
                source.Anchor, new PixelPass.Positional(input, new PositionalOperation.BrightPass(Threshold, Softness)), source.Depth, Tint, context.Encoding,
                float.Truncate((float)Size.Pixels(context.Extent)), Jitter, float.Exp2(Layer.Exposure),
                HashSeed.Of(NoiseSequence.LightRays, Seed, BitConverter.SingleToUInt32Bits((float)Clock.At(context).TotalSeconds))))))
            .Traverse(shaft => Glare.Spread(input, Threshold, Softness, _ => shaft.Rays, Layer.Mode, 1f, shaft.Anchor switch {
                LightAnchor.Screen => Seq<Mask>(),
                LightAnchor.Projected => Seq(new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some<PixelPass>(shaft.Rays), Inverted: false)),
            }))
            .As()
            .Map(static staged => staged.Flatten()));
}

public sealed record LensFlare(
    float StarburstDensity = 30f, float StarburstSharpness = 3f, float Shimmer = 0f, float RingMagnification = 0f,
    [property: Range(0, int.MaxValue)] int GhostCount = 5, float GhostFirst = 0.6f, float GhostLast = -1f, float GhostVariation = 0.5f,
    float GhostSoftness = 0.3f, float Fringe = 0f, int Seed = 0) : IEffect<LensFlare> {
    public static LensFlare Default { get; } = new();
    public static LensFlare TriangleLens { get; } = Default with { Aperture = Iris.Create(3, 0.179d, 0.332d, 0d, 1d), Fringe = -0.1f };
    public static LensFlare RingLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0.796d, 0.902d, 1d), Fringe = 0.189f };
    public static LensFlare HexLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0d, 0.902d, 1d), Fringe = 0.052f };
    public static LensFlare RoundLens { get; } = Default with { Aperture = Iris.Create(16, 0d, 1d, 0d, 1d), Fringe = 0.012f };

    public FlareSource Source { get; init; } = new FlareSource.Point(new Vector2(0.3f, 0.4f));
    public ColorRamp HotspotColors { get; init; } = Ramps.White;
    public ColorRamp StarburstColors { get; init; } = Ramps.White;
    public ColorRamp BarColors { get; init; } = Ramps.White;
    public ColorRamp RingColors { get; init; } = Ramps.White;
    public ColorRamp GhostColors { get; init; } = Ramps.White;
    public ShortSideLength HotspotSize { get; init; } = FlareSource.Radius;
    public ShortSideLength HotspotSoftness { get; init; } = ShortSideLength.Across(0.01f, PixelExtent.Reference).ThrowIfFail();
    public ShortSideLength StarburstLength { get; init; } = ShortSideLength.Create(0.5f);
    public ShortSideLength BarLength { get; init; } = ShortSideLength.Across(0.972f / 2f, PixelExtent.Reference).ThrowIfFail();
    public ShortSideLength BarThickness { get; init; } = ShortSideLength.Across(0.004f, PixelExtent.Reference).ThrowIfFail();
    public ShortSideLength RingRadius { get; init; } = ShortSideLength.Create(1f / 2.1f);
    public ShortSideLength RingWidth { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference).ThrowIfFail();
    public ShortSideLength RingSoftness { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference).ThrowIfFail();
    public ShortSideLength GhostSize { get; init; } = FlareSource.Radius;
    public NoiseBasis Basis { get; init; } = new NoiseBasis.Perlin(PerlinNoise.Create(
        NoiseDimensions.Three, Octaves.Create(NoiseBasis.Perlin.Default.Noise.Octaves.Detail, 0.563f, NoiseBasis.Perlin.Default.Noise.Octaves.Lacunarity), 0f, Fractal.Fbm, 0f, 1f));
    public Hold Hold { get; init; } = Hold.MinValue;
    public Angle BarAngle { get; init; }
    public Iris Aperture { get; init; } = StarGlare.Default.Aperture;
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    [Description("Stops of an element, and none hides it")] public Option<float> Hotspot { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Starburst { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Bar { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ring { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ghosts { get; init; } = 0f;

    public EffectNeeds Needs => Source.Needs + Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            { Hotspot.IsNone: true, Starburst.IsNone: true, Bar.IsNone: true, Ring.IsNone: true, Ghosts.IsNone: true } => Option<PixelPass>.None,
            _ => Source.Located(context).Bind(located => located.Traverse(source => (
                    context.Ramp(HotspotColors), context.Ramp(StarburstColors), context.Ramp(BarColors), context.Ramp(RingColors), context.Ramp(GhostColors))
                .Apply((hotspot, starburst, bar, ring, ghosts) => Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Flare(
                    source.Anchor, source.Depth, new FlareHotspot(hotspot, Hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent)),
                    new FlareStarburst(starburst, Starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Hold.Held(Clock.At(context)).TotalSeconds),
                    new FlareBar(bar, Bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle),
                    new FlareRing(ring, Ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification),
                    new FlareGhosts(ghosts, Ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness),
                    Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.LensFlare, Seed), HashSeed.Of(NoiseSequence.LensFlare, Seed, 1u),
                    context.Encoding))))).As()),
        };
}

public closed record Defocus : IEffect<Defocus> {
    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus;

    public sealed record Curvature(
        [property: Description("Width over height of its sharp area, 0 for a band")][property: Range(0d, double.PositiveInfinity)] float Aspect = 1f) : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public sealed record Tilt : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public static Defocus Default { get; } = new Depth();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference).ThrowIfFail();
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);
    public float Fringe { get; init; }

    public EffectNeeds Needs
        => this switch {
            Depth => new() { Guides = [GuideRole.Depth] },
            Uniform or Curvature or Tilt => EffectNeeds.None,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Uniform => new PointSpread.Bokeh(Aperture, Fringe, new Vector4((float)Radius.Pixels(context.Extent)))
                .Convolved(input, context.Extent, WrapMode.Clamp)
                .Map(static pass => Some(pass)),
            Depth => (from guide in context.Guide(GuideRole.Depth)
                      from camera in context.Camera
                      select (Guide: guide, Camera: camera))
                .Traverse(scene => Bokeh.Depth(input, scene.Guide, Aperture, Fringe, scene.Camera, Radius.Pixels(context.Extent))).As()
                .Map(static gathered => gathered.Flatten()),
            Curvature curvature => Focal(input, context.Extent, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
            Tilt tilt => Focal(input, context.Extent, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
        };

    private Fin<Option<PixelPass>> Focal(PixelPass input, PixelExtent frame, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
        => from region in aspect switch {
            > 0f => DistanceField.Ellipse.Validated(new Vector2(extent / aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
            _ => new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f),
        }
           from focal in Bokeh.Focal(
               input, Aperture, Fringe, frame, region, placement.Frame(frame), feather, power, (float)Radius.Pixels(frame))
           select Some(focal);
}

public sealed record LensProfile(double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile> {
    public static LensProfile Default { get; } = new();

    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
            .Traverse(rendering => Dispersion switch {
                0d => input.Through(Map(rendering)),
                _ => CoordinateMap.Dispersed(context.Integration, Lens, Dispersion, lens => Varied(rendering, lens)).Map(PixelPass (samples) => new PixelPass.Warped(input, samples)),
            })
            .As();

    public CoordinateMap Map(Projection.Rectilinear rendering) => Varied(rendering, Lens);

    private CoordinateMap.Reprojection Varied(Projection.Rectilinear rendering, LensDistortion lens) {
        (Projection output, Projection input) = Direction.Paired(rendering with { Distortion = lens }, new Projection.Fitted(rendering with { Distortion = Lens }, Fit));
        return new CoordinateMap.Reprojection(output, input, Quaternion.Identity, Resampling.Sampling, Resampling.Edges);
    }
}

[SmartEnum<string>]
public sealed partial class LensDirection {
    public static readonly LensDirection Distort = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Distort)), static (distorted, fitted) => (distorted, fitted));
    public static readonly LensDirection Undistort = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Undistort)), static (distorted, fitted) => (fitted, distorted));

    [UseDelegateFromConstructor]
    public partial (Projection Output, Projection Input) Paired(Projection distorted, Projection fitted);
}

public sealed record AxialAberration : IEffect<AxialAberration> {
    public static AxialAberration Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(20d, PixelExtent.Reference).ThrowIfFail();
    public Iris Aperture { get; init; } = Defocus.Default.Aperture;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => new PointSpread.Bokeh(Aperture, 0d, new Vector4(0.5f, 0f, 1f, 0f) * (float)Radius.Pixels(context.Extent)).Convolved(input, context.Extent, WrapMode.Clamp)
            .Map(static pass => Some(pass));
}

public closed record LensDirt {
    public sealed record Specks(float Coverage = 0.2f, int Seed = 0) : LensDirt {
        public ShortSideLength Scale { get; init; } = ShortSideLength.Across(0.05f, PixelExtent.Reference).ThrowIfFail();
    }

    public PixelPass Soil(PixelExtent extent)
        => this switch {
            Specks { Coverage: var coverage, Scale: var scale, Seed: var seed } => new PixelPass.Generated(
                extent, new ProceduralField.Spectral(2d, scale.Pixels(extent), coverage, HashSeed.Of(NoiseSequence.StarGlare, seed))),
        };
}

public sealed record Bloom([property: Range(0d, double.PositiveInfinity)] float DirtGain = 1f) : IEffect<Bloom> {
    public static Bloom Default { get; } = new();

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(0.5f);
    [Range(0d, 1d)] public float Strength { get; init; } = 0.7f * float.Pow(0.15f, 1.5f);
    public Option<LensDirt> Dirt { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Strength switch {
            0f => Option<PixelPass>.None,
            _ => Glare.Spread(input, 0f, 0f,
                light => Dirt.Fold<PixelPass>(
                    new PixelPass.Filtered(light, new ImageFilter.Bloom((int)float.Log2(float.Max(1f, (float)Size.Pixels(context.Extent))) - 1)),
                    (bloomed, dirt) => Glare.Dirt(bloomed, dirt.Soil(context.Extent), DirtGain)),
                BlendingMode.Normal, Strength, []),
        };
}

public sealed record VeilingGlare(
    [property: Description("0 spreads as a frame Widest spans, 1 as one Narrowest spans")][property: Range(0d, 1d)] float Size = 0.5f) : IEffect<VeilingGlare> {
    public static VeilingGlare Default { get; } = new();

    [Description("Angle a frame's greater side spans at size 0")] public Angle Widest { get; init; } = Angle.FromDegrees(180);
    [Description("Angle a frame's greater side spans at size 1")] public Angle Narrowest { get; init; } = Angle.FromDegrees(10);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, 0f, 0f,
            light => new PointSpread.Veiling(double.Lerp((double)Widest.Degrees, (double)Narrowest.Degrees, double.Cbrt(Size)) / int.Max(context.Extent.Width, context.Extent.Height))
                .Convolved(light, context.Extent, WrapMode.Black),
            BlendingMode.Normal, 1f, []);
}

public sealed record StarGlare : IEffect<StarGlare> {
    public static StarGlare Default { get; } = new();

    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(2d, PixelExtent.Reference).ThrowIfFail();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Aperture.Obstruction switch {
            1d => Option<PixelPass>.None,
            _ => Glare.Spread(input, 0f, 0f,
                light => new PointSpread.Diffraction(Aperture, Radius.Pixels(context.Extent), context.Working).Convolved(light, context.Extent, WrapMode.Black),
                BlendingMode.Normal, 1f, []),
        };
}

public sealed record Ghosts(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.1f,
    [property: Range(1, int.MaxValue)] int Iterations = 3, float Modulation = 0.25f) : IEffect<Ghosts> {
    public static Ghosts Default { get; } = new();

    public ShortSideLength Softness { get; init; } = ShortSideLength.Of(16d, PixelExtent.Reference).ThrowIfFail();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, Threshold, Knee,
            light => new PixelPass.Filtered(light, new ImageFilter.Ghosts((float)(Softness.Pixels(context.Extent) / 3d), Iterations, Modulation)),
            BlendingMode.Add, 1f, []);
}

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette;

    public sealed record Outline(
        [property: Range(0f, 2f)] float Width = 0.8f,
        [property: Range(0f, 2f)] float Height = 0.8f,
        [property: Description("0 draws a rectangle, 1 an ellipse")][property: Range(0f, 1f)] float Roundness = 1f) : Vignette {
        public UnitPoint Center { get; init; } = UnitPoint.Center;
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);
    }

    public static Vignette Default { get; } = new Natural();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            Natural => context.Camera.Bind(static camera => camera.Rectilinear)
                .Map(lens => new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens))),
            Outline outline => Some(new PositionalOperation.Pull(
                context.Encoded(outline.Pull),
                new PullField.Coverage(
                    new DistanceField.Placed(
                        new DistanceField.Box(context.Extent.Point(new Vector2(outline.Width, outline.Height) / 2f), outline.Roundness), context.Extent.Point(outline.Center.Vector), Angle.Zero),
                    DistanceField.Band(outline.Feather, context.Extent)))),
        }).Map(PixelPass (pull) => new PixelPass.Positional(input, pull));
}

public sealed record Halation(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 2f, [property: Range(0d, double.PositiveInfinity)] float Knee = 1f)
    : IEffect<Halation> {
    public static Halation Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(64d * 0.2d, PixelExtent.Reference).ThrowIfFail();
    public Unicolour Color { get; init; } = new("#FF5900");

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, Threshold, Knee,
            light => new PixelPass.Filtered(
                new PixelPass.Point(light, new ColorTransform.Affine(Matrix4x4.CreateScale(context.Working.Linear(Color).AsVector3()))),
                new ImageFilter.Gaussian(Radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)),
            BlendingMode.Add, 1f, []);
}
