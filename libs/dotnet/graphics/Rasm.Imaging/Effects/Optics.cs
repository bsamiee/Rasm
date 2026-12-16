using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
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

public closed record FlareSource {
    public sealed record Point(Vector2 At) : FlareSource;

    public sealed record Sun : FlareSource;

    public sealed record Light(Guid Id) : FlareSource;

    public static FlareSource Default { get; } = new Point(new Vector2(0.5f));

    public static ShortSideLength Radius { get; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.03f));

    public bool Occlusion { get; init; } = true;

    public EffectNeeds Needs
        => this switch {
            Point => EffectNeeds.None,
            Sun => new() { Guides = Occluders },
            Light { Id: var id } => new() { Guides = Occluders, Lights = [id] },
        };

    private Seq<GuideRole> Occluders => Occlusion ? [GuideRole.Depth] : [];

    public Fin<Option<(LightAnchor Anchor, Option<PixelPass> Depth)>> Located(EffectContext context)
        => this switch {
            Point { At: var at } => Some<(LightAnchor, Option<PixelPass>)>((new LightAnchor.Screen(context.Extent.Point(at)), None)),
            Sun => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this)).Bind(lights => lights.Sun.Traverse(target => Projected(target, context)).As()),
            Light { Id: var id } => context.Light(id).Bind(target => Projected(target, context)).Map(static source => Some(source)),
        };

    private Fin<(LightAnchor Anchor, Option<PixelPass> Depth)> Projected(Vector4 target, EffectContext context)
        => from anchor in context.View.Map(LightAnchor (camera) => new LightAnchor.Projected(camera, target))
           from depth in Occlusion ? context.Required(GuideRole.Depth).Map(static plane => Some(plane)) : Fin.Succ(Option<PixelPass>.None)
           select (anchor, depth);
}

public sealed record LightRays(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Softness = 0.1f,
    float Jitter = 0f, int Seed = 0) : IEffect<LightRays>, IDomains<LightRays> {
    public static Seq<DomainRule<LightRays>> Domains { get; } = [
        DomainRule.Of(static (LightRays state) => state.Threshold, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 4d)) }),
    ];

    public static LightRays Default { get; } = new();

    public FlareSource Source { get; init; } = FlareSource.Default;
    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(0.5d * double.Hypot(PixelExtent.Reference.Width, PixelExtent.Reference.Height)));
    public Unicolour Tint { get; init; } = new(ColourSpace.Rgb, 1d);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Source.Needs + From.Needs + (Jitter is 0f ? EffectNeeds.None : Clock.Needs);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Source.Located(context).Bind(located => located.Traverse(source => From.Masks(input, context).Map(EffectResult (masks) =>
            new EffectResult.Light(new PixelPass.Generated(context.Extent, new ProceduralField.Rays(
                source.Anchor, Glare.Bright(input, Threshold, Softness, masks), source.Depth, Tint, context.Encoding, float.Truncate((float)Size.Pixels(context.Extent)), Jitter,
                HashSeed.Of(NoiseSequence.LightRays, Seed, BitConverter.SingleToUInt32Bits((float)Clock.At(context).TotalSeconds))))))).As());
}

public sealed record LensFlare(
    float StarburstDensity = 30f, float StarburstSharpness = 3f, float Shimmer = 0f, float RingMagnification = 0f,
    [property: Range(0, int.MaxValue)] int GhostCount = 5, float GhostFirst = 0.6f, float GhostLast = -1f, float GhostVariation = 0.5f,
    float GhostSoftness = 0.3f, float Fringe = 0f, int Seed = 0) : IEffect<LensFlare>, IDomains<LensFlare> {
    public static Seq<DomainRule<LensFlare>> Domains { get; } = [
        DomainRule.Of(static (LensFlare state) => state.Fringe, static _ => Scale.Free with { Usual = Some((-0.3d, 0.3d)) }),
    ];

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
    public ShortSideLength HotspotSoftness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.01f));
    public ShortSideLength StarburstLength { get; init; } = ShortSideLength.Create(0.5f);
    public ShortSideLength BarLength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.972f / 2f));
    public ShortSideLength BarThickness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.004f));
    public ShortSideLength RingRadius { get; init; } = ShortSideLength.Create(1f / 2.1f);
    public ShortSideLength RingWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public ShortSideLength RingSoftness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public ShortSideLength GhostSize { get; init; } = FlareSource.Radius;
    public NoiseBasis Basis { get; init; } = new NoiseBasis.Perlin(PerlinNoise.Create(
        NoiseDimensions.Three, Octaves.Create(NoiseBasis.Perlin.Default.Noise.Octaves.Detail, 0.563f, NoiseBasis.Perlin.Default.Noise.Octaves.Lacunarity), 0f, Fractal.Fbm, 0f, 1f));
    public Hold Hold { get; init; } = Hold.MinValue;
    public Angle BarAngle { get; init; }
    public Iris Aperture { get; init; } = StarGlare.Default.Aperture;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    [Description("Stops of an element, and none hides it")] public Option<float> Hotspot { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Starburst { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Bar { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ring { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ghosts { get; init; } = 0f;

    private bool Dark => Hotspot.IsNone && Starburst.IsNone && Bar.IsNone && Ring.IsNone && (Ghosts.IsNone || GhostCount is 0);

    public EffectNeeds Needs => Dark ? EffectNeeds.None : Starburst.IsSome && Shimmer is not 0f ? Source.Needs + Clock.Needs : Source.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            { Dark: true } => Option<EffectResult>.None,
            _ => Source.Located(context).Bind(located => located.Traverse(source => (
                    context.Ramp(HotspotColors), context.Ramp(StarburstColors), context.Ramp(BarColors), context.Ramp(RingColors), context.Ramp(GhostColors))
                .Apply(EffectResult (hotspot, starburst, bar, ring, ghosts) => new EffectResult.Light(new PixelPass.Generated(context.Extent, new ProceduralField.Flare(
                    source.Anchor, source.Depth, new FlareHotspot(hotspot, Hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent)),
                    new FlareStarburst(starburst, Starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Hold.Held(Clock.At(context)).TotalSeconds),
                    new FlareBar(bar, Bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle),
                    new FlareRing(ring, Ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification),
                    new FlareGhosts(ghosts, Ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness),
                    Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.LensFlare, Seed), HashSeed.Of(NoiseSequence.LensFlare, Seed, 1u),
                    context.Encoding))))).As()),
        };
}

public closed record Defocus : IEffect<Defocus>, IDomains<Defocus> {
    public static Seq<DomainRule<Defocus>> Domains { get; } = [
        DomainRule.Of(static (Defocus state) => state.Radius.Value, static _ => Scale.Free.Within(0d, 0.25d) with { Usual = Some((0d, 0.05d)) }),
    ];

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

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);
    public float Fringe { get; init; }

    public EffectNeeds Needs => this is Depth && (float)Radius.Value > 0f ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius.Value is 0f ? Option<EffectResult>.None : context.Varied(input, Radius).Bind(radius => this switch {
            Uniform => Blurred(input, context.Extent, Aperture, Fringe, radius, None),
            Depth => from guide in context.Required(GuideRole.Depth)
                     from camera in context.View
                     from gathered in Bokeh.Depth(input, guide, Aperture, Fringe, camera, radius)
                     select gathered.Map(static EffectResult (pass) => pass),
            Curvature curvature => Focal(input, context.Extent, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2, radius),
            Tilt tilt => Focal(input, context.Extent, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1, radius),
        });

    internal static Fin<Option<EffectResult>> Blurred(PixelPass input, PixelExtent extent, Iris iris, double fringe, VaryingNumber radius, Option<Vector4> channels)
        => radius.Coverage.Match(
            None: () => new PointSpread.Bokeh(iris, fringe, channels.IfNone(Vector4.One) * radius.Value).Convolved(input, extent, WrapMode.Clamp),
            Some: plane => {
                double cap = Gaussian.Reach(radius);
                float minimum = radius.Least * radius.Value;
                Matrix4x4 gain = Matrix4x4.CreateScale(radius.Value - minimum) with { Translation = new Vector3(minimum) };
                PixelPass sampled = new PixelPass.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear));
                PixelPass radii = new PixelPass.Point(sampled.Opaque, new ColorTransform.Affine(gain));
                return Gaussian.Taps(cap * iris.Reach).Map(PixelPass (_) => new PixelPass.Filtered(input, new ImageFilter.BokehGather(iris, fringe, radii, 0d, cap, channels)));
            }).Map(static pass => Some<EffectResult>(pass));

    private Fin<Option<EffectResult>> Focal(
        PixelPass input, PixelExtent frame, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power, VaryingNumber radius)
        => from region in aspect switch {
            > 0f => DistanceField.Ellipse.Validated(new Vector2(extent / aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
            _ => new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f),
        }
           from focal in Bokeh.Focal(input, Aperture, Fringe, frame, region, placement.Frame(frame), feather, power, radius)
           select Some<EffectResult>(focal);
}

public sealed record LensProfile(double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile>, IDomains<LensProfile> {
    public static Seq<DomainRule<LensProfile>> Domains { get; } = [
        DomainRule.Of(static (LensProfile state) => state.Dispersion, static _ => Scale.Free with { Usual = Some((0d, 0.15d)) }),
    ];

    public static LensProfile Default { get; } = new();

    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
            .Traverse(rendering => Dispersion switch {
                0d => Seq(new WarpSample(Map(rendering), Vector4.One)),
                _ => CoordinateMap.Dispersed(context.Integration, Lens, Dispersion, lens => Varied(rendering, lens)),
            })
            .As()
            .Map(static moved => moved.Map(EffectResult (samples) => new EffectResult.Movement(samples)));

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

public sealed record AxialAberration : IEffect<AxialAberration>, IDomains<AxialAberration> {
    public static Seq<DomainRule<AxialAberration>> Domains { get; } = [
        DomainRule.Of(static (AxialAberration state) => state.Radius.Value, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static AxialAberration Default { get; } = new();

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(20d));
    public Iris Aperture { get; init; } = Defocus.Default.Aperture;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius.Value is 0f ? Option<EffectResult>.None
            : context.Varied(input, Radius).Bind(radius => Defocus.Blurred(input, context.Extent, Aperture, 0d, radius, new Vector4(0.5f, 0f, 1f, 0f)));
}

public closed record LensDirt {
    public sealed record Specks(float Coverage = 0.2f, int Seed = 0) : LensDirt {
        public ShortSideLength Scale { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.05f));
    }

    public PixelPass Soil(PixelExtent extent)
        => this switch {
            Specks { Coverage: var coverage, Scale: var scale, Seed: var seed } => new PixelPass.Generated(
                extent, new ProceduralField.Spectral(2d, scale.Pixels(extent), coverage, HashSeed.Of(NoiseSequence.StarGlare, seed))),
        };
}

public sealed record Bloom([property: Range(0d, double.PositiveInfinity)] float DirtGain = 1f) : IEffect<Bloom>, IDomains<Bloom> {
    public static Seq<DomainRule<Bloom>> Domains { get; } = [
        DomainRule.Of(static (Bloom state) => state.Strength, static _ => Scale.Percent with { Usual = Some((0d, 0.25d)) }),
    ];

    public static Bloom Default { get; } = new();

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(0.5f);
    [Range(0d, 1d)] public float Strength { get; init; } = 0.12f;
    public Option<LensDirt> Dirt { get; init; }
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    [Range(0d, double.PositiveInfinity)] public float Threshold { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Spread(input, From, Strength, Threshold, Knee, bright => {
            int levels = int.Max(0, double.ILogB(double.Max(1d, Size.Pixels(context.Extent))) - 1);
            PixelPass glow = new PixelPass.Filtered(bright, new ImageFilter.Bloom(levels));
            return Fin.Succ(Dirt.Fold(glow, (light, dirt) => Glare.Dirt(light, dirt.Soil(context.Extent), DirtGain)));
        });
}

public sealed record VeilingGlare(
    [property: Description("0 spreads as a frame Widest spans, 1 as one Narrowest spans")][property: Range(0d, 1d)] float Size = 0.5f) : IEffect<VeilingGlare>, IDomains<VeilingGlare> {
    public static Seq<DomainRule<VeilingGlare>> Domains { get; } = [
        DomainRule.Of(static (VeilingGlare state) => state.Size, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static VeilingGlare Default { get; } = new();

    [Description("Angle a frame's greater side spans at size 0")] public Angle Widest { get; init; } = Angle.FromDegrees(180);
    [Description("Angle a frame's greater side spans at size 1")] public Angle Narrowest { get; init; } = Angle.FromDegrees(10);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    [Range(0d, 1d)] public float Strength { get; init; } = 1f;
    [Range(0d, double.PositiveInfinity)] public float Threshold { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Spread(input, From, Strength, Threshold, Knee, bright =>
            new PointSpread.Veiling(double.Lerp((double)Widest.Degrees, (double)Narrowest.Degrees, double.Cbrt(Size)) / int.Max(context.Extent.Width, context.Extent.Height))
                .Convolved(bright, context.Extent, WrapMode.Black));
}

public sealed record StarGlare : IEffect<StarGlare>, IDomains<StarGlare> {
    public static Seq<DomainRule<StarGlare>> Domains { get; } = [
        DomainRule.Of(static (StarGlare state) => state.Radius, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.02d)) }),
    ];

    public static StarGlare Default { get; } = new();

    public static StarGlare Sparkle { get; } = Default with {
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
        From = new Coverage(
            CoverageSource.Peaks.Default,
            new CoverageLayer(new CoverageSource.Scattered(new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.06f)) {
                Density = 0.8f, Life = NodaTime.Duration.FromSeconds(1.2d),
            })) {
                Response = ToneCurve.Validated([new UnitPoint(Fraction.MinValue, Fraction.Clamped(0.4f)), new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]).ThrowIfFail(),
            }),
        Radius = ShortSideLength.Create(0.003f),
        Recovery = 5f,
    };

    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;
    [Description("Stops of light that clipped highlights regain before they spread")] public float Recovery { get; init; }

    [Range(0d, 1d)] public float Strength { get; init; } = 1f;
    [Range(0d, 1d)] public float SpectralSpread { get; init; } = 1f;
    [Range(0d, double.PositiveInfinity)] public float Threshold { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }

    private bool Dark => Strength is 0f || (float)Radius is 0f || Aperture.Obstruction is 1d;

    public EffectNeeds Needs => Dark ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Dark ? Option<EffectResult>.None : context.Spread(input, From, Strength, Threshold, Knee, bright =>
            from valid in Fault.Unless(SpectralSpread is >= 0f and <= 1f, ImagingReason.Range, SpectralSpread)
            from light in new PointSpread.Diffraction(Aperture, Radius.Pixels(context.Extent), context.Working)
                .Convolved(bright.Exposed(Recovery), context.Extent, WrapMode.Black)
            select light is PixelPass.Convolved blur && SpectralSpread is not 1f
                ? new PixelPass.Convolved(blur.Input, new PixelPass.Point(blur.Spread, new ColorTransform.Affine(
                    Matrix4x4.Lerp(Matrix4x4.Create(new Vector4(Vector3.One * context.Working.Luminance.X, 0f),
                        new Vector4(Vector3.One * context.Working.Luminance.Y, 0f), new Vector4(Vector3.One * context.Working.Luminance.Z, 0f), Vector4.UnitW),
                        Matrix4x4.Identity, SpectralSpread))), blur.Border)
                : light);
}

public sealed record Ghosts(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.1f,
    [property: Range(1, int.MaxValue)] int Iterations = 3, float Modulation = 0.25f) : IEffect<Ghosts>, IDomains<Ghosts> {
    public static Seq<DomainRule<Ghosts>> Domains { get; } = [
        DomainRule.Of(static (Ghosts state) => state.Modulation, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (Ghosts state) => state.Threshold, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 4d)) }),
    ];

    public static Ghosts Default { get; } = new();

    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    public EffectNeeds Needs => From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => From.Masks(input, context).Map(masks => Some<EffectResult>(new EffectResult.Light(new PixelPass.Filtered(
            Glare.Bright(input, Threshold, Knee, masks), new ImageFilter.Ghosts((float)(Softness.Pixels(context.Extent) / 3d), Iterations, Modulation)))));
}

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette;

    public sealed record Outline(
        [property: Range(0f, 2f)] float Width = 0.8f,
        [property: Range(0f, 2f)] float Height = 0.8f,
        [property: Description("0 draws a rectangle, 1 an ellipse")][property: Range(0f, 1f)] float Roundness = 1f) : Vignette, IDomains<Outline> {
        public static Seq<DomainRule<Outline>> Domains { get; } = [
            DomainRule.Of(static (Outline state) => state.Width, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0.2d, 1.4d)) }),
        ];

        public UnitPoint Center { get; init; } = UnitPoint.Center;
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);
    }

    public static Vignette Default { get; } = new Natural();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            Natural => context.Camera.Bind(static camera => camera.Rectilinear)
                .Map(lens => new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens))),
            Outline outline => Some(new PositionalOperation.Pull(
                context.Encoded(outline.Pull),
                new PullField.Coverage(
                    new DistanceField.Placed(
                        new DistanceField.Box(context.Extent.Point(new Vector2(outline.Width, outline.Height) / 2f), outline.Roundness), context.Extent.Point(outline.Center.Vector), Angle.Zero),
                    DistanceField.Band(outline.Feather, context.Extent)))),
        }).Map(EffectResult (pull) => new PixelPass.Positional(input, pull));
}

public sealed record Halation(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 2f, [property: Range(0d, double.PositiveInfinity)] float Knee = 1f)
    : IEffect<Halation>, IDomains<Halation> {
    public static Seq<DomainRule<Halation>> Domains { get; } = [
        DomainRule.Of(static (Halation state) => state.Radius, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static Halation Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(64d * 0.2d));
    public Unicolour Color { get; init; } = new("#FF5900");
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    public EffectNeeds Needs => From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius is 0f ? Option<EffectResult>.None : From.Masks(input, context).Map(masks => Some<EffectResult>(new EffectResult.Light(new PixelPass.Filtered(
            new PixelPass.Point(Glare.Bright(input, Threshold, Knee, masks), new ColorTransform.Affine(Matrix4x4.CreateScale(context.Working.Linear(Color).AsVector3()))),
            new ImageFilter.Gaussian(Radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)))));
}
