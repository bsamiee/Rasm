using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct FogLayer(
    Matrix4x4 Frame, Vector4 Window, NoiseTerms Density, float Start, float Attenuation, float Cutoff, float Variation, uint Parallel, int Seed, uint Period, uint Stream);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct StarfieldLayer(
    Matrix4x4 Frame, NoiseTerms Stars, NoiseTerms Twinkle, NoiseTerms Nebula, Vector4 Star, Vector2 Cloud, int Seed, uint Period, uint Stream);

internal sealed record Fog(NoiseSource Noise, float Variation, Length Start, float Amount, Seq<RampStop> Colors, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<Fog> {
    private const uint Stream = 13u;

    public Option<Length> Attenuation { get; init; }
    public Option<Length> Cutoff { get; init; }
    public Option<ShortSideLength> Diffusion { get; init; }

    public static Fog Default { get; } = new(
        NoiseSource.Default with { Basis = NoiseBasis.Perlin.Default with { Dimensions = NoiseDimensions.Four, Octaves = new(4f, 0.2f, 2f) } }, 0f, Length.Zero, 1f,
        [new(new Unicolour(ColourSpace.Rgb, 0.85098d, 0.85098d, 0.85098d), 0f)], GeneratedLayer.Default, 0, Timing.Default) { Attenuation = Length.FromFeet(100) };

    public static Fog Haze { get; } = Default with {
        Attenuation = None,
        Amount = 0.35f,
        Diffusion = ShortSideLength.Create(0.75f * ReferenceFrame.GreaterSide),
        Colors = Presets.Solid(new Vector3(Metering.MiddleGray)),
    };

    public static Seq<(string Name, Func<Fog, Fog> Look)> Looks { get; } = [(nameof(Haze), static _ => Haze)];

    public static Seq<GuideRole> Guides(Fog state) => state.Attenuation.IsSome ? [GuideRole.Depth] : [];

    public static Fin<Option<PixelPass>> Pass(Fog state, PixelPass input, PassContext context) =>
        from colors in RampLight.Of(state.Colors, context.Working)
        from layer in state.Attenuation.Match(
            Some: attenuation => (from camera in context.Camera
                                  from lens in camera.Window
                                  from depth in context.Guide(GuideRole.Depth)
                                  select (Lens: lens, Depth: depth))
                .Traverse(view => Scattered(state, colors, view.Lens.Window, view.Lens.Parallel, view.Depth, attenuation, context)).As(),
            None: () => Veil(colors, context).Map(static veil => Some(veil)))
        select layer.Map(PixelPass (held) => state.Layer.Over(input, Diffused(state, input, held, context), state.Amount));

    private static Fin<PixelPass> Scattered(Fog state, ColorRamp colors, Vector4 window, uint parallel, PixelPass depth, Length attenuation, PassContext context) =>
        from table in RampLight.Table(colors.Samples, context)
        let density = NoiseTerms.Of(state.Noise, (float)state.Timing.At(context).TotalSeconds)
        select (PixelPass)new PixelPass.Kernel(
            new PixelKernel<FogLayer>(new FogLayer(
                new Matrix4x4(FieldPlacement.Default.Frame(context.Extent)), window, density, (float)state.Start.Meters, (float)attenuation.Meters,
                state.Cutoff.Map(static cutoff => (float)cutoff.Meters).IfNone(float.PositiveInfinity), state.Variation, parallel, state.Seed, 0u, Stream)),
            [table, depth], context.Extent);

    private static Fin<PixelPass> Veil(ColorRamp colors, PassContext context) =>
        RampLight.Associated([colors.Samples[^1]], context).Map(PixelPass (texel) => new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)));

    private static PixelPass Diffused(Fog state, PixelPass input, PixelPass layer, PassContext context) =>
        state.Diffusion.Match(
            Some: radius => layer.Times(new PixelPass.Filtered(
                new PixelPass.Positional(input, new PositionalOperation.Unpremultiply()).Opaque, new ImageFilter.Gaussian(radius.Pixels(context.Extent) / 3d, WrapMode.Clamp))),
            None: () => layer);
}

internal sealed record Starfield(
    FieldPlacement Placement, NoiseBasis Stars, ShortSideLength StarScale, ShortSideLength StarRadius, Seq<RampStop> StarColors, float StarExposure, float Twinkle, float TwinkleRate,
    NoiseSource Nebula, float NebulaDensity, Seq<RampStop> NebulaColors, float NebulaExposure, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<Starfield> {
    private const uint Stream = 14u;

    public static Starfield Default { get; } = new(
        FieldPlacement.Default, new NoiseBasis.Voronoi(VoronoiNoise.Create(NoiseDimensions.Three, new Octaves(2.56f, 0.165441f, 2.6f), VoronoiFeature.F1, 0.4f, 1f, 1f)),
        ShortSideLength.Create(0.1f), ShortSideLength.Create(0.1f), Presets.Grayscale, 0f, 0f, 0f,
        NoiseSource.Default with { Basis = NoiseBasis.Perlin.Default with { Octaves = new(6f, 0.56f, 2f), Distortion = 0.1f } },
        0.5f, Presets.Grayscale, 0f, GeneratedLayer.Added, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(Starfield state, PixelPass input, PassContext context) =>
        from stars in RampLight.Of(state.StarColors, context.Working)
        from clouds in RampLight.Of(state.NebulaColors, context.Working)
        from table in RampLight.Table([.. stars.Samples, .. clouds.Samples], context)
        let time = (float)state.Timing.At(context).TotalSeconds
        let field = NoiseTerms.Of(new NoiseSource(state.Stars, state.StarScale, state.StarScale, 0f, 0f, 0f), 0f)
        let glint = NoiseTerms.Of(NoiseBasis.Perlin.Plain with { Dimensions = NoiseDimensions.Four })
        let nebula = NoiseTerms.Of(state.Nebula, time)
        select Some<PixelPass>(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<StarfieldLayer>(new StarfieldLayer(
                new Matrix4x4(state.Placement.Frame(context.Extent)), field, glint, nebula,
                new Vector4(float.Exp2(state.StarExposure), state.StarScale / (float)state.StarRadius, state.Twinkle, state.TwinkleRate * time),
                new Vector2(float.Exp2(state.NebulaExposure), state.NebulaDensity), state.Seed, 0u, Stream)),
            [table], context.Extent)));
}
