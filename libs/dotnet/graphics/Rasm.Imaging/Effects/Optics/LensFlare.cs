using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LensFlare(
    float StarburstDensity = 30f, float StarburstSharpness = 3f, float Shimmer = 0f, float RingMagnification = 0f,
    [property: Range(0, int.MaxValue)] int GhostCount = 5, float GhostFirst = 0.6f, float GhostLast = -1f, float GhostVariation = 0.5f,
    float GhostSoftness = 0.3f, float Fringe = 0f, int Seed = 0) : IEffect<LensFlare> {
    private static readonly ShortSideLength s_sourceRadius = ShortSideLength.Across(0.2f * 0.3f / 2f, PixelExtent.Reference);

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
    public ShortSideLength HotspotSize { get; init; } = s_sourceRadius;
    public ShortSideLength HotspotSoftness { get; init; } = ShortSideLength.Across(0.01f, PixelExtent.Reference);
    public ShortSideLength StarburstLength { get; init; } = ShortSideLength.Create(0.5f);
    public ShortSideLength BarLength { get; init; } = ShortSideLength.Across(0.972f / 2f, PixelExtent.Reference);
    public ShortSideLength BarThickness { get; init; } = ShortSideLength.Across(0.004f, PixelExtent.Reference);
    public ShortSideLength RingRadius { get; init; } = ShortSideLength.Create(1f / 2.1f);
    public ShortSideLength RingWidth { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference);
    public ShortSideLength RingSoftness { get; init; } = ShortSideLength.Across(0.02f, PixelExtent.Reference);
    public ShortSideLength GhostSize { get; init; } = s_sourceRadius;
    public NoiseBasis Basis { get; init; } = new NoiseBasis.Perlin(PerlinNoise.Create(
        NoiseDimensions.Three, Octaves.Create(NoiseBasis.Perlin.Default.Noise.Octaves.Detail, 0.563f, NoiseBasis.Perlin.Default.Noise.Octaves.Lacunarity), 0f, Fractal.Fbm, 0f, 1f));
    public Hold Hold { get; init; } = Hold.MinValue;
    public Angle BarAngle { get; init; }
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    [Description("Stops of an element, and none hides it")] public Option<float> Hotspot { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Starburst { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Bar { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ring { get; init; } = 0f;
    [Description("Stops of an element, and none hides it")] public Option<float> Ghosts { get; init; } = 0f;

    public EffectNeeds Needs => Source.Needs + Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Seq(Hotspot, Starburst, Bar, Ring, Ghosts).Exists(static exposure => exposure.IsSome) switch {
            true => Source.Located(context).Bind(located => located.Traverse(source => (
                    RampTable.Of(HotspotColors, context.Working, RampSampling.Endpoint), RampTable.Of(StarburstColors, context.Working, RampSampling.Endpoint),
                    RampTable.Of(BarColors, context.Working, RampSampling.Endpoint), RampTable.Of(RingColors, context.Working, RampSampling.Endpoint),
                    RampTable.Of(GhostColors, context.Working, RampSampling.Endpoint))
                .Apply((hotspot, starburst, bar, ring, ghosts) => Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Flare(
                    source.Anchor, source.Depth, new FlareHotspot(hotspot, Hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent)),
                    new FlareStarburst(starburst, Starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Hold.Held(Clock.At(context)).TotalSeconds),
                    new FlareBar(bar, Bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle),
                    new FlareRing(ring, Ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification),
                    new FlareGhosts(ghosts, Ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness),
                    Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), HashSeed.Of(NoiseStream.LensFlare, Seed), HashSeed.Of(NoiseStream.LensFlare, Seed, 1u),
                    context.Encoding))))).As()),
            false => Option<PixelPass>.None,
        };
}
