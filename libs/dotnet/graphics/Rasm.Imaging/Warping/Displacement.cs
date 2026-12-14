using System.Numerics;
using System.Text.Json.Serialization;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MapReading {
    public static readonly MapReading Gradient = new("gradient");
    public static readonly MapReading Luma = new("luma");
    public static readonly MapReading Offsets = new("offsets");

    public PixelPass Pass(
        PixelPass input, PixelExtent extent, Option<PixelFrame> map, Option<ShortSideLength> tile, ShortSideLength softness, Vector2 amount, float rotation, Gamut working, float exposure,
        Sampling sampling, WrapMode wrap)
        => new PixelPass.Warped(input, [new WarpSample(
            Switch(
                (Source: map.Match(
                        Some: image => Fit(this == Offsets ? PixelPass.Of(image) : PixelPass.Of(image, new ColorEncoding(working, new Transfer.Linear())), image.Extent, tile, extent), None: () => input).Straight,
                    Sigma: softness.Pixels(extent), Gain: Matrix3x2.CreateScale(-amount * extent.ShortSide) * Matrix3x2.CreateRotation(-rotation), Working: working, Exposure: exposure, Sampling: sampling, Wrap: (wrap, wrap)),
                gradient: static state => (CoordinateMap)new CoordinateMap.Gradient(
                    Relief(state.Source, state.Sigma, state.Working, state.Exposure), state.Gain * (float)(-double.Sqrt(double.Tau) * state.Sigma / 8d), None, state.Sampling, state.Wrap),
                luma: static state => new CoordinateMap.Offsets(Relief(state.Source, state.Sigma, state.Working, state.Exposure), Offset(state.Gain, 1f), state.Sampling, state.Wrap),
                offsets: static state => new CoordinateMap.Offsets(state.Source, Offset(state.Gain, -1f), state.Sampling, state.Wrap)),
            Vector4.One)]);

    private static PixelPass.Filtered Relief(PixelPass source, double sigma, Gamut working, float exposure)
        => (working.Luminance / (Metering.MiddleGray * float.Exp2(-exposure))) switch {
            var weights => new PixelPass.Filtered(
                new PixelPass.Point(source, ColorTransform.Of([
                    new ColorTransform.Affine(new Matrix4x4(weights.X, weights.X, weights.X, 0f, weights.Y, weights.Y, weights.Y, 0f, weights.Z, weights.Z, weights.Z, 0f, 0f, 0f, 0f, 1f)),
                    new ColorTransform.Range(Some((0f, 0f)), None),
                    new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f),
                ])),
                new ImageFilter.Gaussian(sigma, WrapMode.Clamp)),
        };

    private static Matrix4x4 Offset(Matrix3x2 gain, float down) => Matrix4x4.CreateScale(2f, 2f * down, 0f) * Matrix4x4.CreateTranslation(-1f, -down, 0f) * new Matrix4x4(gain);

    private static PixelPass Fit(PixelPass source, PixelExtent held, Option<ShortSideLength> tile, PixelExtent extent)
        => tile.Match<PixelPass>(
            Some: length => new PixelPass.Generated(extent, new ProceduralField.Tiled(source, Matrix3x2.CreateScale((float)(held.Height / length.Pixels(extent))), None)),
            None: () => new PixelPass.Filtered(source, new ImageFilter.Scale(extent, Sampling.Linear)));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(Raindrops), nameof(Raindrops))]
[JsonDerivedType(typeof(Blocks), nameof(Blocks))]
[JsonDerivedType(typeof(Canvas), nameof(Canvas))]
[JsonDerivedType(typeof(Frosted), nameof(Frosted))]
[JsonDerivedType(typeof(TinyLens), nameof(TinyLens))]
public abstract partial record GlassSurface {

    // --- [REFRACTION]

    public PixelPass Pass(
        PixelPass input, PixelExtent extent, ShortSideLength scale, float strength, ShortSideLength smoothness, Option<ShortSideLength> blur, float time, HashSeed seed, Sampling sampling, WrapMode wrap)
        => new PixelPass.Generated(extent, new ProceduralField.Surface(this, scale, this is Raindrops { Fall: not 0f } ? time : 0f, seed)) switch {
            var surface => BlendingMode.Normal.Composite(
                input,
                new PixelPass.Warped(
                    blur.Match(Some: length => new PixelPass.Filtered(input, new ImageFilter.Gaussian(length.Pixels(extent), WrapMode.Clamp)), None: () => input),
                    [new WarpSample(
                        new CoordinateMap.Gradient(
                            new PixelPass.Filtered(surface, new ImageFilter.Gaussian(smoothness.Pixels(extent), WrapMode.Clamp)),
                            Matrix3x2.CreateScale((float)(-strength * scale.Pixels(extent) * extent.ShortSide / 8d)),
                            Some<PixelPass>(surface),
                            sampling,
                            (wrap, wrap)),
                        Vector4.One)]),
                1f,
                []),
        };

    // --- [CASES]

    public sealed record Raindrops(float Density, float Size, float Variation, float Softness, float Lens, float Trails, Angle Direction, float Fall) : GlassSurface;

    public sealed record Blocks : GlassSurface;

    public sealed record Canvas : GlassSurface;

    public sealed record Frosted(Octaves Octaves) : GlassSurface;

    public sealed record TinyLens : GlassSurface;
}
