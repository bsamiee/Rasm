using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Optics;

// --- [TYPES] ---------------------------------------------------------------------------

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
                    context.Light(new ProceduralField.Rays(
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
    public ColorRamp HotspotColors { get; init; } = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 1d, 0.96d, 0.88d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.38d), 0f, 0.4f, 1f);
    public ColorRamp StarburstColors { get; init; } = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 1d, 0.94d, 0.84d), new Unicolour(ColourSpace.RgbLinear, 0.78d, 0.88d, 1d));
    public ColorRamp BarColors { get; init; } = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 0.58d, 0.86d, 1d), new Unicolour(ColourSpace.RgbLinear, 0.14d, 0.42d, 1d));
    public ColorRamp RingColors { get; init; } = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.82d, 0.9d, 1d));
    public ColorRamp GhostColors { get; init; } = Ramps.Stops(
        (0f, new Unicolour(ColourSpace.RgbLinear, 0.26d, 0.82d, 0.78d)),
        (0.5f, new Unicolour(ColourSpace.RgbLinear, 0.74d, 0.32d, 0.92d)),
        (1f, new Unicolour(ColourSpace.RgbLinear, 1d, 0.58d, 0.22d)));
    public ShortSideLength HotspotSize { get; init; } = FlareSource.Radius;
    [Description("Radius sampled for occlusion. Uses the hotspot radius when empty.")]
    public Option<ShortSideLength> OcclusionRadius { get; init; }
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

    private Option<float> ActiveGhosts => Ghosts.Filter(_ => GhostCount is not 0);
    private bool Dark => Hotspot.IsNone && Starburst.IsNone && Bar.IsNone && Ring.IsNone && ActiveGhosts.IsNone;

    public EffectNeeds Needs => Dark ? EffectNeeds.None : Starburst.IsSome && Shimmer is not 0f ? Source.Needs + Clock.Needs : Source.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Dark ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                (Bar.IsNone || BarFalloff is >= 0f and < float.PositiveInfinity)
                && (ActiveGhosts.IsNone || (GhostCount > 0 && GhostSpacing is > 0f and < float.PositiveInfinity
                    && GhostVariation is >= 0f and <= 1f && GhostSoftness is >= 0f and < float.PositiveInfinity))
                && (Starburst.IsNone || (StarburstDensity is >= 0f and < float.PositiveInfinity && StarburstSharpness is > 0f and < float.PositiveInfinity))
                && float.IsFinite(Fringe),
                ImagingReason.Range, (BarFalloff, GhostCount, GhostSpacing, GhostVariation, GhostSoftness, StarburstDensity, StarburstSharpness, Fringe))
            from located in Source.Located(context)
            from drawn in located.Traverse(source => (
                    Spectrum(Hotspot, HotspotColors, context), Spectrum(Starburst, StarburstColors, context), Spectrum(Bar, BarColors, context),
                    Spectrum(Ring, RingColors, context), Spectrum(ActiveGhosts, GhostColors, context))
                .Apply((hotspot, starburst, bar, ring, ghosts) => context.Light(new ProceduralField.Flare(
                    source.Anchor, source.Depth,
                    hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent),
                    starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Clock.At(context).Held.TotalSeconds,
                    bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle, BarFalloff,
                    ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification,
                    ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness, GhostSpacing,
                    Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseSequence.LensFlare, Seed), HashSeed.Of(NoiseSequence.LensFlare, Seed, 1u),
                    context.Encoding) { OcclusionRadius = OcclusionRadius }))).As()
            select drawn;

    private static Fin<Option<(RampTable Colors, float Stops)>> Spectrum(Option<float> exposure, ColorRamp colors, EffectContext context)
        => exposure.Traverse(stops => context.Ramp(colors).Map(table => (table, stops))).As();
}
