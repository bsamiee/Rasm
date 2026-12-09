using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Interop;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Fog(NoiseSource Noise, float Variation, Length Start, float Amount, Seq<RampStop> Colors, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<Fog> {
    public Option<Length> Attenuation { get; init; }
    public Option<Length> Cutoff { get; init; }
    public Option<ShortSideLength> Diffusion { get; init; }

    public static Fog Default { get; } = new(
        NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(4f, 0.2f, 2f), 0f, Fractal.Fbm, 0f, 1f)) }, 0f, Length.Zero, 1f,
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
        from colors in RampTables.Of(state.Colors, context.Working)
        from layer in state.Attenuation.Match(
            Some: attenuation => (from camera in context.Camera
                                  from depth in context.Guide(GuideRole.Depth)
                                  select (camera.Lens, Depth: depth))
                .Traverse(view => Scattered(state, colors, view.Lens, view.Depth, attenuation, context)).As(),
            None: () => Veil(colors, context).Map(static veil => Some(veil)))
        select layer.Map(PixelPass (held) => state.Layer.Over(input, Diffused(state, input, held, context), state.Amount));

    private static Fin<PixelPass> Scattered(Fog state, ColorRamp colors, Projection lens, PixelPass depth, Length attenuation, PassContext context) =>
        from table in RampTables.Table(colors.Samples, context)
        from noise in state.Variation is 0f ? default(rasm_metal_noise_source_parameters) : state.Noise.Parameters(state.Timing.At(context).TotalSeconds)
        select (PixelPass)new PixelPass.Kernel(
            new PixelKernel<Fog_layer>(new Fog_layer {
                lens = lens.Parameters,
                noise = noise,
                frame = FieldPlacement.Default.Frame(context.Extent),
                seed = NoiseStream.Fog.Seed(state.Seed).Parameters,
                start = (float)state.Start.Meters,
                attenuation = (float)attenuation.Meters,
                cutoff = state.Cutoff.Map(static cutoff => (float)cutoff.Meters).IfNone(float.PositiveInfinity),
                variation = state.Variation,
            }),
            [table, depth], context.Extent);

    private static Fin<PixelPass> Veil(ColorRamp colors, PassContext context) =>
        RampTables.Associated([colors.Samples[^1]], context).Map(PixelPass (texel) => new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)));

    private static PixelPass Diffused(Fog state, PixelPass input, PixelPass layer, PassContext context) =>
        state.Diffusion.Match(
            Some: radius => layer.Times(new PixelPass.Filtered(input.Straight, new ImageFilter.Gaussian(radius.Pixels(context.Extent) / 3d, WrapMode.Clamp))),
            None: () => layer);
}

internal sealed record Starfield(
    FieldPlacement Placement, NoiseBasis Stars, ShortSideLength StarScale, ShortSideLength StarRadius, Seq<RampStop> StarColors, float StarExposure, float Twinkle, float TwinkleRate,
    NoiseSource Nebula, float NebulaDensity, Seq<RampStop> NebulaColors, float NebulaExposure, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<Starfield> {
    public static Starfield Default { get; } = new(
        FieldPlacement.Default, new NoiseBasis.Voronoi(VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(2.56f, 0.165441f, 2.6f), VoronoiFeature.F1, 0.4f, 1f, 1f)),
        ShortSideLength.Create(0.1f), ShortSideLength.Create(0.1f), Presets.Grayscale, 0f, 0f, 0f,
        NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.56f, 2f), 0.1f, Fractal.Fbm, 0f, 1f)) },
        0.5f, Presets.Grayscale, 0f, GeneratedLayer.Added, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(Starfield state, PixelPass input, PassContext context) =>
        from stars in RampTables.Of(state.StarColors, context.Working)
        from clouds in RampTables.Of(state.NebulaColors, context.Working)
        from table in RampTables.Table([.. stars.Samples, .. clouds.Samples], context)
        let time = state.Timing.At(context).TotalSeconds
        from nebula in state.NebulaDensity <= 0f ? default(rasm_metal_noise_source_parameters) : state.Nebula.Parameters(time)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<Starfield_layer>(new Starfield_layer {
                stars = state.Stars.Parameters,
                glint = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters,
                nebula = nebula,
                frame = state.Placement.Frame(context.Extent),
                seed = NoiseStream.Starfield.Seed(state.Seed).Parameters,
                star_colors = (uint)stars.Samples.Length,
                star_scale = state.StarScale,
                star_radius = state.StarRadius,
                star_exposure = state.StarExposure,
                twinkle = state.Twinkle,
                twinkle_phase = state.TwinkleRate * (float)time,
                nebula_density = state.NebulaDensity,
                nebula_exposure = state.NebulaExposure,
            }),
            [table], context.Extent)));
}
