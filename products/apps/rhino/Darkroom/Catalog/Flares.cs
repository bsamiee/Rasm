using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class FlareAnchor {
    public static readonly FlareAnchor Frame = new("frame", [], static (position, _, context) => Some<LightAnchor>(new LightAnchor.Screen(context.Extent.Point(position))));
    public static readonly FlareAnchor Sun = new("sun", [GuideRole.Depth], static (_, _, context) =>
        context.Lights.ToFin(Fault.Of(DarkroomReason.Lights, Sun)).Map(lights => lights.Sun.Bind(direction => Projected(context, new Vector4(direction, 0f)))));
    public static readonly FlareAnchor Light = new("light", [GuideRole.Depth], static (_, light, context) =>
        light.Traverse(target => context.Lights.ToFin(Fault.Of(DarkroomReason.Lights, (Light, target))).Map(lights =>
            lights.Points.Find(target).Map(static point => new Vector4(point, 1f)) || lights.Directions.Find(target).Map(static direction => new Vector4(direction, 0f)))).As()
        .Map(located => located.Flatten().Bind(target => Projected(context, target))));

    public Seq<GuideRole> Occluders { get; }

    [UseDelegateFromConstructor]
    public partial Fin<Option<LightAnchor>> Locate(Vector2 position, Option<Guid> light, PassContext context);

    private static Option<LightAnchor> Projected(PassContext context, Vector4 target) => context.Camera.Map(LightAnchor (camera) => new LightAnchor.Projected(camera, target));
}

internal sealed record FlareSource(FlareAnchor Anchor, Vector2 Position, bool Occlusion) {
    public Option<Guid> Light { get; init; }

    public static FlareSource Default { get; } = new(FlareAnchor.Frame, new Vector2(0.5f), Occlusion: true);

    public Seq<GuideRole> Guides => Occlusion ? Anchor.Occluders : [];

    public Seq<Guid> Lights => Light.Filter(_ => Anchor == FlareAnchor.Light).ToSeq();

    public Fin<Option<(LightAnchor Anchor, Option<PixelPass> Depth)>> Located(PassContext context)
        => Anchor.Locate(Position, Light, context).Map(located =>
            from anchor in located
            from depth in Guides.IsEmpty ? Some(Option<PixelPass>.None) : context.Guide(GuideRole.Depth).Map(static guide => Some(guide))
            select (anchor, depth));
}

internal sealed record LensFlare(
    FlareSource Source, Seq<RampStop> HotspotColors, ShortSideLength HotspotSize, ShortSideLength HotspotSoftness,
    Seq<RampStop> StarburstColors, ShortSideLength StarburstLength, NoiseBasis Basis, float StarburstDensity, float StarburstSharpness, float Shimmer, Hold Hold,
    Seq<RampStop> BarColors, ShortSideLength BarLength, ShortSideLength BarThickness, Angle BarAngle,
    Seq<RampStop> RingColors, ShortSideLength RingRadius, ShortSideLength RingWidth, ShortSideLength RingSoftness, float RingMagnification,
    Seq<RampStop> GhostColors, ShortSideLength GhostSize, int GhostCount, float GhostFirst, float GhostLast, float GhostVariation, float GhostSoftness,
    Iris Aperture, float Fringe, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<LensFlare> {
    private static readonly ShortSideLength s_sourceRadius = ShortSideLength.Create(0.2f * 0.3f / 2f * ReferenceFrame.GreaterSide);

    public Option<float> Hotspot { get; init; }
    public Option<float> Starburst { get; init; }
    public Option<float> Bar { get; init; }
    public Option<float> Ring { get; init; }
    public Option<float> Ghosts { get; init; }

    public static LensFlare Default { get; } = new(
        FlareSource.Default with { Position = new(0.3f, 1f - 0.6f) }, Presets.White, s_sourceRadius, ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide),
        Presets.White, ShortSideLength.Create(0.5f),
        new NoiseBasis.Perlin(PerlinNoise.Create(
            NoiseDimensions.Three, Octaves.Create(NoiseBasis.Perlin.Default.Noise.Octaves.Detail, 0.563f, NoiseBasis.Perlin.Default.Noise.Octaves.Lacunarity), 0f, Fractal.Fbm, 0f, 1f)),
        30f, 3f, 0f, Hold.MinValue,
        Presets.White, ShortSideLength.Create(0.972f / 2f * ReferenceFrame.GreaterSide), ShortSideLength.Create(0.004f * ReferenceFrame.GreaterSide), Angle.Zero,
        Presets.White, ShortSideLength.Create(1f / 2.1f), ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0f,
        Presets.White, s_sourceRadius, 5, 0.6f, -1f, 0.5f, 0.3f, Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d), 0f, GeneratedLayer.Added, 0, Timing.Default) {
        Hotspot = 0f, Starburst = 0f, Bar = 0f, Ring = 0f, Ghosts = 0f,
    };

    public static LensFlare TriangleLens { get; } = Default with { Aperture = Iris.Create(3, 0.179d, 0.332d, 0d, 1d), Fringe = -0.1f };
    public static LensFlare RingLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0.796d, 0.902d, 1d), Fringe = 0.189f };
    public static LensFlare HexLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0d, 0.902d, 1d), Fringe = 0.052f };
    public static LensFlare RoundLens { get; } = Default with { Aperture = Iris.Create(16, 0d, 1d, 0d, 1d), Fringe = 0.012f };

    public static Seq<(string Name, Func<LensFlare, LensFlare> Look)> Looks { get; } = [
        (nameof(TriangleLens), static _ => TriangleLens), (nameof(RingLens), static _ => RingLens), (nameof(HexLens), static _ => HexLens), (nameof(RoundLens), static _ => RoundLens)];

    public static Seq<GuideRole> Guides(LensFlare state) => state.Source.Guides;

    public static Seq<Guid> Lights(LensFlare state) => state.Source.Lights;

    public static Fin<Option<PixelPass>> Pass(LensFlare state, PixelPass input, PassContext context)
        => state.Hotspot.IsSome || state.Starburst.IsSome || state.Bar.IsSome || state.Ring.IsSome || state.Ghosts.IsSome
            ? state.Source.Located(context).Bind(located => located.Traverse(source => state.Layered(input, source.Anchor, source.Depth, context)).As())
            : Option<PixelPass>.None;

    private Fin<PixelPass> Layered(PixelPass input, LightAnchor anchor, Option<PixelPass> depth, PassContext context)
        => from hotspot in RampTables.Of(HotspotColors, context.Working)
           from starburst in RampTables.Of(StarburstColors, context.Working)
           from bar in RampTables.Of(BarColors, context.Working)
           from ring in RampTables.Of(RingColors, context.Working)
           from ghosts in RampTables.Of(GhostColors, context.Working)
           select Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Flare(
               anchor, depth, new FlareHotspot(hotspot, Hotspot, HotspotSize, DistanceField.Band(HotspotSoftness, context.Extent)),
               new FlareStarburst(starburst, Starburst, StarburstLength, Basis, StarburstDensity, StarburstSharpness, Shimmer * (float)Hold.Held(Timing.At(context)).TotalSeconds),
               new FlareBar(bar, Bar, BarLength, (float)BarThickness.Pixels(context.Extent), BarAngle),
               new FlareRing(ring, Ring, RingRadius, RingWidth, DistanceField.Band(RingSoftness, context.Extent), RingMagnification),
               new FlareGhosts(ghosts, Ghosts, (float)GhostSize.Pixels(context.Extent), GhostCount, GhostFirst, GhostLast, GhostVariation, GhostSoftness),
               Aperture, Fringe, FieldPlacement.Default.Frame(context.Extent), NoiseStream.LensFlare.Seed(Seed, 0u), NoiseStream.LensFlare.Seed(Seed, 1u), context.Encoding)));
}

internal sealed record LightRays(
    float Threshold, float Softness, FlareSource Source, ShortSideLength Size, float Jitter, Unicolour Tint,
    GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<LightRays> {
    public static LightRays Default { get; } = new(
        1f, 0.1f, FlareSource.Default, ShortSideLength.Create(0.5f * float.Hypot(ReferenceFrame.GreaterSide, 1f)), 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d),
        GeneratedLayer.Added, 0, Timing.Default);

    public static Seq<GuideRole> Guides(LightRays state) => state.Source.Guides;

    public static Seq<Guid> Lights(LightRays state) => state.Source.Lights;

    public static Fin<Option<PixelPass>> Pass(LightRays state, PixelPass input, PassContext context)
        => from located in state.Source.Located(context)
           let shafts = located.Map(source => (source.Anchor, Rays: new PixelPass.Generated(context.Extent, new ProceduralField.Rays(
               source.Anchor, new PixelPass.Positional(input, new PositionalOperation.BrightPass(state.Threshold, state.Softness)), source.Depth, state.Tint, context.Encoding,
               float.Truncate(state.Size * context.Extent.ShortSide), state.Jitter, float.Exp2(state.Layer.Exposure),
               NoiseStream.LightRays.Seed(state.Seed, BitConverter.SingleToUInt32Bits((float)state.Timing.At(context).TotalSeconds))))))
           from staged in shafts.Traverse(shaft => Glare.Spread(input, state.Threshold, state.Softness, _ => shaft.Rays, state.Layer.Mode, 1f, shaft.Anchor.Switch(
               shaft.Rays,
               screen: static (_, _) => Seq<Mask>(),
               projected: static (rays, _) => Seq(new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some<PixelPass>(rays), Inverted: false))))).As()
           select staged.Flatten();
}
