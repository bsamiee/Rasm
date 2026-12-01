using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct AnchorTerms(Matrix4x4 WorldToView, Vector4 Window, Vector4 Target, Vector2 Position, uint Projected, uint Parallel) {
    public static AnchorTerms Framed(Vector2 position) => new(Matrix4x4.Identity, Vector4.Zero, Vector4.Zero, position, 0u, 0u);

    public static Option<AnchorTerms> World(PassContext context, Vector4 target) =>
        from camera in context.Camera
        from lens in camera.Window
        select new AnchorTerms(camera.WorldToView, lens.Window, target, Vector2.Zero, 1u, lens.Parallel);
}

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct FlareTerms(
    AnchorTerms Anchor, NoiseTerms Streaks, Matrix4x4 Frame, Vector4 Gains, Vector4 Starburst, Vector4 Ring, Vector4 Ghosts, Vector4 Iris, float HotspotSize, float HotspotBand, float BarLength,
    float BarThickness, float BarAngle, float GhostGain, float GhostSoftness, float Circumradius, float Fringe, int Blades, int GhostCount, int Seed, uint Stream);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct FlareOcclusion(AnchorTerms Anchor, float Radius);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct RayOcclusion(AnchorTerms Anchor);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct RayMarch(AnchorTerms Anchor, float Reach, float Jitter, float Gain, int Seed, uint Period, uint Stream);

[SmartEnum<string>]
internal sealed partial class FlareAnchor {
    public static readonly FlareAnchor Frame = new("frame", [], static (position, _, _) => Some(AnchorTerms.Framed(position)));
    public static readonly FlareAnchor Sun = new("sun", [GuideRole.Depth], static (_, _, context) =>
        context.Lights.ToFin(Fault.Of(DarkroomReason.Lights, "Sun flare anchor")).Map(lights => lights.Sun.Bind(direction => AnchorTerms.World(context, new Vector4(direction, 0f)))));
    public static readonly FlareAnchor Light = new("light", [GuideRole.Depth], static (_, light, context) =>
        light.Traverse(target => context.Lights.ToFin(Fault.Of(DarkroomReason.Lights, target)).Map(lights =>
            lights.Points.Find(target).Map(static point => new Vector4(point, 1f)) | lights.Directions.Find(target).Map(static direction => new Vector4(direction, 0f)))).As()
        .Map(located => located.Flatten().Bind(target => AnchorTerms.World(context, target))));

    public Seq<GuideRole> Occluders { get; }

    [UseDelegateFromConstructor]
    public partial Fin<Option<AnchorTerms>> Locate(Vector2 position, Option<Guid> light, PassContext context);
}

internal sealed record FlareSource(FlareAnchor Anchor, Vector2 Position, bool Occlusion) {
    public Option<Guid> Light { get; init; }

    public static FlareSource Default { get; } = new(FlareAnchor.Frame, new Vector2(0.5f), Occlusion: true);

    public Seq<GuideRole> Guides => Occlusion ? Anchor.Occluders : [];

    public Fin<Option<(AnchorTerms Anchor, Option<PixelPass> Depth)>> Located(PassContext context) =>
        Anchor.Locate(Position, Light, context).Map(located =>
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
    private const uint Stream = 19u;

    private static readonly ShortSideLength SourceRadius = ShortSideLength.Create(0.2f * 0.3f / 2f * ReferenceFrame.GreaterSide);

    public Option<float> Hotspot { get; init; }
    public Option<float> Starburst { get; init; }
    public Option<float> Bar { get; init; }
    public Option<float> Ring { get; init; }
    public Option<float> Ghosts { get; init; }

    public static LensFlare Default { get; } = new(
        FlareSource.Default with { Position = new(0.3f, 1f - 0.6f) }, Presets.White, SourceRadius, ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide),
        Presets.White, ShortSideLength.Create(0.5f), NoiseBasis.Perlin.Default with { Octaves = NoiseBasis.Perlin.Default.Octaves with { Roughness = 0.563f } }, 30f, 3f, 0f, Hold.MinValue,
        Presets.White, ShortSideLength.Create(0.972f / 2f * ReferenceFrame.GreaterSide), ShortSideLength.Create(0.004f * ReferenceFrame.GreaterSide), Angle.Zero,
        Presets.White, ShortSideLength.Create(1f / 2.1f), ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0f,
        Presets.White, SourceRadius, 5, 0.6f, -1f, 0.5f, 0.3f, Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d), 0f, GeneratedLayer.Added, 0, Timing.Default) {
        Hotspot = 0f, Starburst = 0f, Bar = 0f, Ring = 0f, Ghosts = 0f,
    };

    public static LensFlare NachoLens { get; } = Default with { Aperture = Iris.Create(3, 0.179d, 0.332d, 0d, 1d), Fringe = -0.1f };
    public static LensFlare RingLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0.796d, 0.902d, 1d), Fringe = 0.189f };
    public static LensFlare HexLens { get; } = Default with { Aperture = Iris.Create(6, 0d, 0d, 0.902d, 1d), Fringe = 0.052f };
    public static LensFlare RoundLens { get; } = Default with { Aperture = Iris.Create(16, 0d, 1d, 0d, 1d), Fringe = 0.012f };

    public static Seq<(string Name, Func<LensFlare, LensFlare> Look)> Looks { get; } = [
        (nameof(NachoLens), static _ => NachoLens), (nameof(RingLens), static _ => RingLens), (nameof(HexLens), static _ => HexLens), (nameof(RoundLens), static _ => RoundLens)];

    public static Seq<GuideRole> Guides(LensFlare state) => state.Source.Guides;

    public static Fin<Option<PixelPass>> Pass(LensFlare state, PixelPass input, PassContext context) =>
        Seq(state.Hotspot, state.Starburst, state.Bar, state.Ring, state.Ghosts).Exists(static gain => gain.IsSome)
            ? state.Source.Located(context).Bind(located => located.Traverse(source => state.Layered(input, source.Anchor, source.Depth, context)).As())
            : Option<PixelPass>.None;

    private Fin<PixelPass> Layered(PixelPass input, AnchorTerms anchor, Option<PixelPass> depth, PassContext context) =>
        from hotspot in RampLight.Of(HotspotColors, context.Working)
        from starburst in RampLight.Of(StarburstColors, context.Working)
        from bar in RampLight.Of(BarColors, context.Working)
        from ring in RampLight.Of(RingColors, context.Working)
        from ghosts in RampLight.Of(GhostColors, context.Working)
        from table in RampLight.Table([.. hotspot.Samples, .. starburst.Samples, .. bar.Samples, .. ring.Samples, .. ghosts.Samples], context)
        let streaks = NoiseTerms.Of(Basis)
        let layer = new PixelPass.Kernel(new PixelKernel<FlareTerms>(Terms(anchor, streaks, context)), [table], context.Extent)
        select Layer.Over(input, depth.Match<PixelPass>(
            Some: guide => new PixelPass.Kernel(
                new PixelKernel<FlareOcclusion>(new FlareOcclusion(anchor, (float)HotspotSize.Pixels(context.Extent))), [layer, guide], context.Extent),
            None: () => layer));

    private FlareTerms Terms(AnchorTerms anchor, NoiseTerms streaks, PassContext context) =>
        (context.Extent, Shimmer * (float)Hold.Held(Timing.At(context)).TotalSeconds) switch {
            var (extent, shimmer) => new FlareTerms(
                anchor, streaks, new Matrix4x4(FieldPlacement.Default.Frame(extent)), new Vector4(Gain(Hotspot), Gain(Starburst), Gain(Bar), Gain(Ring)),
                new Vector4(StarburstLength, StarburstDensity / float.Tau, StarburstSharpness, shimmer), new Vector4(RingRadius, RingWidth, DistanceField.Band(RingSoftness, extent), RingMagnification),
                new Vector4((float)GhostSize.Pixels(extent), GhostFirst, GhostLast, GhostVariation),
                new Vector4((float)Aperture.Rotation, (float)Aperture.Roundness, (float)Aperture.Obstruction, (float)Aperture.Squeeze), HotspotSize, DistanceField.Band(HotspotSoftness, extent),
                BarLength, (float)BarThickness.Pixels(extent), (float)BarAngle.Radians, Gain(Ghosts), GhostSoftness, (float)Aperture.Circumradius, Fringe, Aperture.Blades, GhostCount, Seed, Stream),
        };

    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);
}

internal sealed record LightRays(
    float Threshold, float Softness, FlareSource Source, ShortSideLength Size, float Jitter, Unicolour Tint,
    GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<LightRays> {
    private const uint Stream = 20u;

    public static LightRays Default { get; } = new(
        1f, 0.1f, FlareSource.Default, ShortSideLength.Create(0.5f * float.Hypot(ReferenceFrame.GreaterSide, 1f)), 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d),
        GeneratedLayer.Added, 0, Timing.Default);

    public static Seq<GuideRole> Guides(LightRays state) => state.Source.Guides;

    public static Fin<Option<PixelPass>> Pass(LightRays state, PixelPass input, PassContext context) =>
        state.Source.Located(context).Bind(located => located.Traverse(source =>
            from tint in RampLight.Table(RampLight.Lights([state.Tint], context.Working), context)
            from rays in Glare.Spread(input, state.Threshold, state.Softness, light => state.Marched(light, tint, source.Anchor, source.Depth, context), state.Layer.Mode, 1f, [])
            select rays).As()).Map(static staged => staged.Flatten());

    private PixelPass Marched(PixelPass light, PixelPass tint, AnchorTerms anchor, Option<PixelPass> depth, PassContext context) =>
        new PixelPass.Kernel(
            new PixelKernel<RayMarch>(new RayMarch(
                anchor, float.Truncate(Size * context.Extent.ShortSide), Jitter, float.Exp2(Layer.Exposure), Seed, BitConverter.SingleToUInt32Bits((float)Timing.At(context).TotalSeconds), Stream)),
            [depth.Match(
                Some: guide => new PixelPass.Kernel(new PixelKernel<RayOcclusion>(new RayOcclusion(anchor)), [light, guide], context.Extent),
                None: () => light), tint],
            context.Extent);
}
