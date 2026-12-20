using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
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
           from depth in Occlusion ? context.Required(GuideRole.Depth).Map(static plane => Some(plane)) : Option<PixelPass>.None
           select (anchor, depth);
}

public sealed record LightRays(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 0.6f, [property: Range(0d, double.PositiveInfinity)] float Softness = 0.1f,
    float Jitter = 0f, int Seed = 0) : IEffect<LightRays>, IDomains<LightRays> {
    public static Seq<DomainRule<LightRays>> Domains { get; } = [
        DomainRule.Of(static (LightRays state) => state.Threshold, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 4d)) }),
    ];

    public static LightRays Default { get; } = new();

    [Description("Power of the fade along each shaft")]
    [Range(0d, double.PositiveInfinity)] public float Falloff { get; init; } = 2f;
    [Range(1, int.MaxValue)] public int Samples { get; init; } = 32;
    [Range(0d, double.PositiveInfinity)] public float Strength { get; init; } = 0.55f;
    public FlareSource Source { get; init; } = FlareSource.Default;
    public ShortSideLength Size { get; init; } =
        ShortSideLength.Create(PixelExtent.Reference.Share(0.5d * double.Hypot(PixelExtent.Reference.Width, PixelExtent.Reference.Height)));
    public Unicolour Tint { get; init; } = new(ColourSpace.Rgb, 1d);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : Source.Needs + From.Needs + (Jitter is 0f ? EffectNeeds.None : Clock.Needs);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Strength is 0f ? Option<EffectResult>.None
            : Samples < 1 || Falloff is not (>= 0f and < float.PositiveInfinity) || Jitter is not (>= 0f and <= 1f)
                ? Fault.Of(ImagingReason.Range, (Samples, Falloff, Jitter))
                : Source.Located(context).Bind(located => located.Traverse(source => From.Masks(input, context).Map(EffectResult (masks) =>
                    context.Layer(new ProceduralField.Rays(
                        source.Anchor, Glare.Bright(input, Threshold, Softness, masks), source.Depth, Tint, context.Encoding,
                        (float)Size.Pixels(context.Extent), Jitter, Falloff, Samples, Strength,
                        HashSeed.Of(NoiseSequence.LightRays, Seed, BitConverter.SingleToUInt32Bits((float)Clock.At(context).Held.TotalSeconds)))))).As());
}

public sealed record LensFlare(
    float StarburstDensity = 30f, float StarburstSharpness = 3f, float Shimmer = 0f, float RingMagnification = 0f,
    [property: Range(0, int.MaxValue)] int GhostCount = 7, float GhostFirst = 0.6f, float GhostLast = -1.4f, float GhostVariation = 0.72f,
    float GhostSoftness = 0.55f, float Fringe = 0.055f, int Seed = 0) : IEffect<LensFlare>, IDomains<LensFlare> {
    public static Seq<DomainRule<LensFlare>> Domains { get; } = [
        DomainRule.Of(static (LensFlare state) => state.Fringe, static _ => Scale.Free with { Usual = Some((-0.3d, 0.3d)) }),
    ];

    public static LensFlare Default { get; } = new();
    public static LensFlare TriangleLens { get; } = Default with { Aperture = Iris.Create(3, 0.179d, 0.332d, 0d, 1d), Fringe = -0.1f };
    public static LensFlare RingLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0.796d, 0.902d, 1d), Fringe = 0.189f };
    public static LensFlare HexLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0d, 0.902d, 1d), Fringe = 0.052f };
    public static LensFlare RoundLens { get; } = Default with { Aperture = Iris.Create(16, 0d, 1d, 0d, 1d), Fringe = 0.012f };

    public FlareSource Source { get; init; } = new FlareSource.Point(new Vector2(0.3f, 0.4f));
    public ColorRamp HotspotColors { get; init; } = Ramps.Sampled(
        static share => new Unicolour(ColourSpace.RgbLinear, 1d, 0.96d, 0.88d)
            .Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.38d), ColourSpace.RgbLinear, share),
        0f, 0.4f, 1f);
    public ColorRamp StarburstColors { get; init; } = Ramps.Sampled(
        static share => new Unicolour(ColourSpace.RgbLinear, 1d, 0.94d, 0.84d)
            .Mix(new Unicolour(ColourSpace.RgbLinear, 0.78d, 0.88d, 1d), ColourSpace.RgbLinear, share),
        0f, 1f);
    public ColorRamp BarColors { get; init; } = Ramps.Sampled(
        static share => new Unicolour(ColourSpace.RgbLinear, 0.58d, 0.86d, 1d)
            .Mix(new Unicolour(ColourSpace.RgbLinear, 0.14d, 0.42d, 1d), ColourSpace.RgbLinear, share),
        0f, 1f);
    public ColorRamp RingColors { get; init; } = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.82d, 0.9d, 1d));
    public ColorRamp GhostColors { get; init; } = Ramps.Sampled(
        static share => share < 0.5f
            ? new Unicolour(ColourSpace.RgbLinear, 0.26d, 0.82d, 0.78d).Mix(new Unicolour(ColourSpace.RgbLinear, 0.74d, 0.32d, 0.92d), ColourSpace.RgbLinear, 2f * share)
            : new Unicolour(ColourSpace.RgbLinear, 0.74d, 0.32d, 0.92d).Mix(new Unicolour(ColourSpace.RgbLinear, 1d, 0.58d, 0.22d), ColourSpace.RgbLinear, 2f * (share - 0.5f)),
        0f, 0.5f, 1f);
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
        NoiseDimensions.Three,
        Octaves.Create(NoiseBasis.Perlin.Default.Noise.Octaves.Detail, 0.563f, NoiseBasis.Perlin.Default.Noise.Octaves.Lacunarity), 0f, Fractal.Fbm, 0f, 1f));
    public Angle BarAngle { get; init; }
    [Description("Power of the fade along the streak")]
    [Range(0d, double.PositiveInfinity)] public float BarFalloff { get; init; } = 2f;
    [Description("Spacing power, with 1 for even spacing and higher values gathering ghosts at the first position")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public float GhostSpacing { get; init; } = 1.45f;
    public Iris Aperture { get; init; } = StarGlare.Default.Aperture;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    [Description("Stops of an element, and none hides it")] public Option<float> Hotspot { get; init; } = 1.4f;
    [Description("Stops of an element, and none hides it")] public Option<float> Starburst { get; init; } = 0.3f;
    [Description("Stops of an element, and none hides it")] public Option<float> Bar { get; init; } = -0.3f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ring { get; init; } = -3.3f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ghosts { get; init; } = -3.35f;

    private bool Dark => Hotspot.IsNone && Starburst.IsNone && Bar.IsNone && Ring.IsNone && (Ghosts.IsNone || GhostCount is 0);

    public EffectNeeds Needs => Dark ? EffectNeeds.None : Starburst.IsSome && Shimmer is not 0f ? Source.Needs + Clock.Needs : Source.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Dark ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                (Bar.IsNone || BarFalloff is >= 0f and < float.PositiveInfinity)
                && (Ghosts.IsNone || (GhostCount >= 0 && (GhostCount is 0 || GhostSpacing is > 0f and < float.PositiveInfinity)
                    && GhostVariation is >= 0f and <= 1f && GhostSoftness is >= 0f and < float.PositiveInfinity))
                && (Starburst.IsNone || (StarburstDensity is >= 0f and < float.PositiveInfinity && StarburstSharpness is > 0f and < float.PositiveInfinity))
                && float.IsFinite(Fringe),
                ImagingReason.Range, (BarFalloff, GhostCount, GhostSpacing, GhostVariation, GhostSoftness, StarburstDensity, StarburstSharpness, Fringe))
            from located in Source.Located(context)
            from drawn in located.Traverse(source => (
                    context.Ramp(HotspotColors), context.Ramp(StarburstColors), context.Ramp(BarColors), context.Ramp(RingColors), context.Ramp(GhostColors))
                .Apply((hotspot, starburst, bar, ring, ghosts) => context.Layer(new ProceduralField.Flare(
                    source.Anchor, source.Depth,
                    hotspot, Hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent),
                    starburst, Starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Clock.At(context).Held.TotalSeconds,
                    bar, Bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle, BarFalloff,
                    ring, Ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification,
                    ghosts, Ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness, GhostSpacing,
                    Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.LensFlare, Seed), HashSeed.Of(NoiseSequence.LensFlare, Seed, 1u),
                    context.Encoding)))).As()
            select drawn;
}

public closed record Defocus : IEffect<Defocus>, IDomains<Defocus> {
    public static Seq<DomainRule<Defocus>> Domains { get; } = [
        DomainRule.Of(static (Defocus state) => state.Radius.Value, static _ => Scale.Free.Within(0d, 0.25d) with { Usual = Some((0d, 0.05d)) }),
    ];

    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus {
        [Description("Focus distance. When unset, uses the selected lens or camera focus")]
        public Option<UnitsNet.Length> FocusDistance { get; init; }

        [Description("Optical thin-lens override; leaves direct blur radius in place when unset")]
        public Option<LensFocus> Lens { get; init; }
    }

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

    public static Defocus Default { get; } = new Uniform { Radius = ShortSideLength.Create(0.006f) };
    public static Defocus Portrait { get; } = new Depth { Radius = ShortSideLength.Create(0.018f), CatEye = 0.4f, Highlights = 1.5f };
    public static Defocus Miniature { get; } = new Tilt();
    public static Defocus Swirling { get; } = new Curvature { CatEye = 0.55f, Swirl = Angle.FromDegrees(45), Highlights = 2f };

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);
    public float Fringe { get; init; }
    [Description("Fraction of the pupil clipped at a corner")]
    [Range(0d, 1d)] public float CatEye { get; init; }
    [Description("Rotation of the aperture at a corner")] public Angle Swirl { get; init; }
    [Description("Extra weight of white highlights in stops")]
    [Range(0d, 16d)] public float Highlights { get; init; }

    public EffectNeeds Needs
        => (float)Radius.Value is 0f
            ? EffectNeeds.None
            : (this is Depth ? new EffectNeeds { Guides = [GuideRole.Depth] } : EffectNeeds.None) + Radius.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius.Value is 0f ? Option<EffectResult>.None : context.Varied(input, Radius).Bind(radius => this switch {
            Uniform => Blurred(input, context.Extent, Aperture, Fringe, radius, None, CatEye, (float)Swirl.Radians, Highlights),
            Depth depth => from guide in context.Required(GuideRole.Depth)
                           from camera in context.View
                           from gathered in Bokeh.Depth(input, guide, Aperture, Fringe, camera, radius, depth.FocusDistance, depth.Lens, CatEye, (float)Swirl.Radians, Highlights)
                           select gathered.Map(static EffectResult (pass) => pass),
            Curvature curvature => Focal(input, context.Extent, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2, radius),
            Tilt tilt => Focal(input, context.Extent, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1, radius),
        });

    internal static Fin<Option<EffectResult>> Blurred(
        PixelPass input, PixelExtent extent, Iris iris, double fringe, VaryingNumber radius, Option<Vector4> channels, float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => iris.Obstruction is 1d ? Option<EffectResult>.None
            : Bokeh.Uniform(input, extent, iris, fringe, radius, WrapMode.Clamp, channels, catEye, swirl, highlights).Map(static pass => Some<EffectResult>(pass));

    private Fin<Option<EffectResult>> Focal(
        PixelPass input, PixelExtent frame, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power, VaryingNumber radius)
        => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather > 0f, ImagingReason.Range, (aspect, feather))
           from region in aspect switch {
               > 0f => DistanceField.Ellipse.Validated(new Vector2(extent * aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
               _ => new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f),
           }
           from focal in Bokeh.Focal(input, Aperture, Fringe, frame, region, placement.Frame(frame), feather, power, radius, CatEye, (float)Swirl.Radians, Highlights)
           select Some<EffectResult>(focal);
}

public sealed record LensProfile(double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile>, IDomains<LensProfile> {
    public static Seq<DomainRule<LensProfile>> Domains { get; } = [
        DomainRule.Of(static (LensProfile state) => state.Dispersion, static _ => Scale.Free with { Usual = Some((0d, 0.15d)) }),
    ];

    public static LensProfile Default { get; } = new();

    [Description("Radial order of dispersion, 2 for the first coefficient, 4 for the second or 6 for the third")]
    public int Order { get; init; } = 2;
    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
            .Traverse(rendering => {
                Vector2 corner = Vector2.Abs(rendering.Window.Center) + rendering.Window.Size / 2f;
                Vector2 pixels = corner / rendering.Window.Size * new Vector2(rendering.Extent.Width, rendering.Extent.Height);
                double sweep = pixels.Length() * double.Pow(corner.Length(), Order) * double.Abs(Dispersion) / 4d;
                int samples = int.Max(1, int.Min(context.Samples, int.CreateSaturating(double.Ceiling(sweep / 2d))));
                return Dispersion is 0d
                    ? Seq(new WarpSample(Map(rendering), Vector4.One))
                    : CoordinateMap.Dispersed((context with { Samples = samples }).Integration, Lens, Dispersion, Order, lens => Varied(rendering, lens));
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
    [Range(0d, 1d)] public float Red { get; init; } = 0.5f;
    [Range(0d, 1d)] public float Green { get; init; }
    [Range(0d, 1d)] public float Blue { get; init; } = 1f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius.Value is 0f ? Option<EffectResult>.None
            : context.Varied(input, Radius).Bind(radius => Defocus.Blurred(input, context.Extent, Aperture, 0d, radius, new Vector4(Red, Green, Blue, 0f)));
}

public sealed record LensDirt(float Coverage = 0.2f, int Seed = 0) {
    public ShortSideLength Scale { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.05f));

    public PixelPass Soil(PixelExtent extent) => new PixelPass.Generated(extent, new ProceduralField.Spectral(2d, Scale.Pixels(extent), Coverage, HashSeed.Of(NoiseSequence.StarGlare, Seed)));
}

public sealed record Bloom([property: Range(0d, double.PositiveInfinity)] float DirtGain = 1f) : IEffect<Bloom>, IDomains<Bloom> {
    public static Seq<DomainRule<Bloom>> Domains { get; } = [
        DomainRule.Of(static (Bloom state) => state.Strength, static _ => Scale.Percent with { Usual = Some((0d, 0.25d)) }),
        DomainRule.Of(static (Bloom state) => state.Falloff, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 8d)) }),
    ];

    public static Bloom Default { get; } = new();

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(0.5f);
    [Range(0d, 1d)] public float Strength { get; init; } = 0.12f;
    public Option<LensDirt> Dirt { get; init; }
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    [Description("Stops above diffuse white where the bloom begins, or none for all light")]
    public Option<float> Threshold { get; init; }
    [Description("Stops lost with each doubling of halo radius")]
    [Range(0d, double.PositiveInfinity)] public float Falloff { get; init; } = 0.25f;
    [Description("Weight of the sharp core relative to the innermost halo")]
    [Range(0d, double.PositiveInfinity)] public float Core { get; init; } = 1f;
    public Unicolour Tint { get; init; } = new(ColourSpace.RgbLinear, 1d);
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }
    [Description("Pyramid levels that suppress isolated bright samples before spreading their light")]
    [Range(0, int.MaxValue)]
    public int OutlierSuppressionLevels { get; init; } = ImageFilter.Bloom.InitialOutlierSuppressionLevels;

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent extent = context.Extent;
        double support = double.Clamp(Size.Pixels(extent), 1d, int.Max(extent.Width, extent.Height));
        double octaves = double.Max(0d, double.Log2(support) - 1d);
        return Fault.Unless(Strength is >= 0f and <= 1f, ImagingReason.Range, Strength).Bind(_ =>
            context.Spread(input, From, Strength * (float)double.Min(1d, octaves), Threshold.Map(float.Exp2).IfNone(0f), Knee, (bright, size) =>
            from valid in Fault.Unless(Falloff is >= 0f and < float.PositiveInfinity && Core is >= 0f and < float.PositiveInfinity && DirtGain is >= 0f and < float.PositiveInfinity
                && OutlierSuppressionLevels >= 0, ImagingReason.Range, (Falloff, Core, DirtGain, OutlierSuppressionLevels))
            let levels = (int)double.Ceiling(octaves)
            let glow = new PixelPass.Filtered(bright, new ImageFilter.Bloom(levels, Core, Falloff) {
                Tint = context.Working.Linear(Tint).AsVector3(),
                OutermostWeight = levels is 1 ? 1f : (float)(1d + octaves - levels),
                OutlierSuppressionLevels = OutlierSuppressionLevels,
            })
            select Dirt.Fold<PixelPass>(glow, (light, dirt) => Glare.Dirt(light, dirt.Soil(size), DirtGain))));
    }
}

public sealed record VeilingGlare(
    [property: Description("Angular field of view from widest to narrowest")][property: Range(0d, 1d)] float Size = 0.5f) : IEffect<VeilingGlare>, IDomains<VeilingGlare> {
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
        => context.Spread(input, From, Strength, Threshold, Knee, (bright, size) =>
            new PointSpread.Veiling(double.Lerp((double)Widest.Degrees, (double)Narrowest.Degrees, double.Cbrt(Size)) / int.Max(size.Width, size.Height))
                .Convolved(bright, size, WrapMode.Black));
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
        => Dark ? Option<EffectResult>.None : context.Spread(input, From, Strength, Threshold, Knee, (bright, size) =>
            Fault.Unless(SpectralSpread is >= 0f and <= 1f && float.IsFinite(Recovery), ImagingReason.Range, (SpectralSpread, Recovery))
                .Bind(_ => new PointSpread.Diffraction(Aperture, Radius.Pixels(size), context.Working, SpectralSpread)
                    .Convolved(bright.Exposed(Recovery), size, WrapMode.Black)), Radius.Pixels(context.Extent));
}

public sealed record Ghosts(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 0.78f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.12f,
    [property: Range(0, int.MaxValue)] int Copies = 3, float Modulation = 0.25f) : IEffect<Ghosts>, IDomains<Ghosts> {
    public static Seq<DomainRule<Ghosts>> Domains { get; } = [
        DomainRule.Of(static (Ghosts state) => state.Modulation, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (Ghosts state) => state.Threshold, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 4d)) }),
    ];

    public static Ghosts Default { get; } = new();

    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
    public Iris Aperture { get; init; } = StarGlare.Default.Aperture;
    public float First { get; init; } = 2.13f;
    public float Last { get; init; } = -0.97f;
    [Description("Red and blue displacement as a share of distance from the optical axis")]
    public float ColorShift { get; init; } = 0.012f;
    [Description("Width of the last reflection relative to the first")]
    [Range(0d, double.PositiveInfinity)] public float Spread { get; init; } = 2f;
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    public EffectNeeds Needs => Copies is 0 || Aperture.Obstruction is 1d ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Copies is 0 || Aperture.Obstruction is 1d ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                Threshold is >= 0f and < float.PositiveInfinity && Knee is >= 0f and < float.PositiveInfinity
                && Modulation is >= 0f and <= 1f && Spread is >= 0f and < float.PositiveInfinity
                && float.IsFinite(First) && float.IsFinite(Last) && float.IsFinite(ColorShift),
                ImagingReason.Range, (Threshold, Knee, Modulation, Spread, First, Last, ColorShift))
            from masks in From.Masks(input, context)
            let bright = Glare.Bright(input, Threshold, Knee, masks)
            let radius = (float)Softness.Pixels(context.Extent)
            from narrow in Bokeh.Uniform(bright, context.Extent, Aperture, 0d, new VaryingNumber(radius), WrapMode.Black)
            from wide in Copies is 1 || Spread is 1f ? narrow : Bokeh.Uniform(bright, context.Extent, Aperture, 0d, new VaryingNumber(radius * Spread), WrapMode.Black)
            select Some<EffectResult>(new EffectResult.Light(new PixelPass.Filtered(narrow, new ImageFilter.Ghosts(wide, Copies, First, Last, Modulation, ColorShift))));
}

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette {
        [Description("Scale on the squared slope of a ray, with 1 for the calibrated lens")]
        [Range(0d, double.PositiveInfinity)] public float Reach { get; init; } = 1f;
    }

    public sealed record Outline(
        [property: Range(0f, 2f)] float Width = 0.8f,
        [property: Range(0f, 2f)] float Height = 0.8f,
        [property: Description("Corner radius as a share of the shorter half-extent")][property: Range(0f, 1f)] float Roundness = 1f) : Vignette, IDomains<Outline> {
        public static Seq<DomainRule<Outline>> Domains { get; } = [
            DomainRule.Of(static (Outline state) => state.Width, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0.2d, 1.4d)) }),
            DomainRule.Of(static (Outline state) => state.Height, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0.2d, 1.4d)) }),
        ];

        public bool Elliptical { get; init; }
        public UnitPoint Center { get; init; } = UnitPoint.Center;
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);

        public Fin<DistanceField.Placed> Boundary(PixelExtent canvas) {
            Vector2 half = canvas.Point(new Vector2(Width, Height) / 2f);
            Fin<DistanceField> field = Elliptical && half is { X: > 0f, Y: > 0f }
                ? DistanceField.Ellipse.Validated(half, 2f).Map<DistanceField>(static ellipse => ellipse)
                : new DistanceField.Box(half, Elliptical ? 0f : Roundness);
            return field.Map(shape => new DistanceField.Placed(shape, canvas.Point(Center.Vector), Angle.Zero));
        }
    }

    public static Vignette Default { get; } = new Natural();
    [Description("Share of highlight detail protected from the vignette")]
    [Range(0d, 1d)] public float Highlights { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless(
               Highlights is >= 0f and <= 1f && this switch {
                   Natural natural => natural.Reach is >= 0f and < float.PositiveInfinity,
                   Outline outline => outline.Width is >= 0f and < float.PositiveInfinity
                       && outline.Height is >= 0f and < float.PositiveInfinity && (outline.Elliptical || outline.Roundness is >= 0f and <= 1f),
               },
               ImagingReason.Range, this)
           let canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent)
           let origin = context.Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero)
           from pull in this switch {
               Natural natural => context.Camera.Bind(static camera => camera.Rectilinear)
                   .Map(lens => new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens, natural.Reach), Highlights)),
               Outline outline => outline.Boundary(canvas).Map(boundary => Some(new PositionalOperation.Pull(
                   context.Encoded(outline.Pull),
                   new PullField.Coverage(boundary with { Center = boundary.Center - origin }, DistanceField.Band(outline.Feather, canvas)), Highlights))),
           }
           select pull.Map(EffectResult (step) => new PixelPass.Positional(input, step));
}

public sealed record Halation(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 0.65f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.15f)
    : IEffect<Halation>, IDomains<Halation> {
    public static Seq<DomainRule<Halation>> Domains { get; } = [
        DomainRule.Of(static (Halation state) => state.Radius, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static Halation Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(64d * 0.2d));
    [Range(0d, 1d)] public float Strength { get; init; } = 0.24f;
    [Description("Red layer reach as a share of the radius")][Range(0d, 1d)] public float Red { get; init; } = 1f;
    [Description("Green layer reach as a share of the radius")][Range(0d, 1d)] public float Green { get; init; } = 0.35f;
    [Description("Blue layer reach as a share of the radius")][Range(0d, 1d)] public float Blue { get; init; }
    public Unicolour Color { get; init; } = new(ColourSpace.RgbLinear, 1d);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    private bool Dark => (float)Radius is 0f || Strength is 0f || (Red, Green, Blue) is (0f, 0f, 0f);

    public EffectNeeds Needs => Dark ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Dark ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                Threshold is >= 0f and < float.PositiveInfinity && Knee is >= 0f and < float.PositiveInfinity && Strength is >= 0f and <= 1f
                && Red is >= 0f and <= 1f && Green is >= 0f and <= 1f && Blue is >= 0f and <= 1f,
                ImagingReason.Range, (Threshold, Knee, Strength, Red, Green, Blue))
            from masks in From.Masks(input, context)
            let bright = Glare.Bright(input, Threshold, Knee, masks)
            let tint = Strength * context.Working.Linear(Color).AsVector3()
            let sigma = Radius.Pixels(context.Extent) / 3d
            let grouped = Seq((Reach: Red, Channel: Vector3.UnitX), (Reach: Green, Channel: Vector3.UnitY), (Reach: Blue, Channel: Vector3.UnitZ))
                .Filter(static layer => layer.Reach > 0f)
                .Fold(Map<float, Vector3>(), static (held, layer) => held.AddOrUpdate(layer.Reach, existing => existing + layer.Channel, layer.Channel))
            select grouped.Fold(Option<PixelPass>.None, (sum, reach, channel) => {
                PixelPass layer = new PixelPass.Point(
                    new PixelPass.Filtered(bright, new ImageFilter.Gaussian(sigma * reach, WrapMode.Clamp)),
                    new ColorTransform.Affine(Matrix4x4.CreateScale(reach * tint * channel)));
                return Some(sum.Match(Some: held => BlendingMode.Normal.Composite(held, layer, 1f, [], AlphaComposition.Plus), None: () => layer));
            }).Map(static EffectResult (light) => new EffectResult.Light(light));
}
