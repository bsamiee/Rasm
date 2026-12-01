using System.Numerics;
using System.Text.Json.Serialization;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using SixLabors.ImageSharp.PixelFormats;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MapReading {
    public static readonly MapReading Gradient = new("gradient");
    public static readonly MapReading Luma = new("luma");
    public static readonly MapReading Offsets = new("offsets");

    public Fin<PixelPass> Pass(
        PixelPass input, PixelExtent extent, Option<PixelFrame> map, Option<ShortSideLength> tile, ShortSideLength softness, Vector2 amount, float rotation, Vector3 luminance, float exposure,
        Sampling sampling, WrapMode wrap) =>
        from source in map.Match(Some: image => Fit(image, tile, extent), None: () => Fin.Succ(input))
        let reach = amount * extent.ShortSide
        let turn = float.SinCos(-rotation)
        let gain = new Matrix3x2(-reach.X * turn.Cos, -reach.X * turn.Sin, reach.Y * turn.Sin, -reach.Y * turn.Cos, 0f, 0f)
        let read = Switch(
            (Source: source, Sigma: softness.Pixels(extent), Gain: gain, Luminance: luminance, Exposure: exposure, Sampling: sampling, Wrap: (wrap, wrap)),
            gradient: static state => (CoordinateMap)new CoordinateMap.Gradient(
                Relief(state.Source, state.Sigma, state.Luminance, state.Exposure), state.Gain * (float)(-double.Sqrt(double.Tau) * state.Sigma / 8d), None, state.Sampling, state.Wrap),
            luma: static state => new CoordinateMap.Offsets(new PixelPass.Point(Relief(state.Source, state.Sigma, state.Luminance, state.Exposure), Offset(state.Gain, 1f)), state.Sampling, state.Wrap),
            offsets: static state => new CoordinateMap.Offsets(new PixelPass.Point(state.Source, Offset(state.Gain, -1f)), state.Sampling, state.Wrap))
        select (PixelPass)new PixelPass.Warped(input, [new WarpSample(read, Vector4.One)]);

    private static PixelPass Relief(PixelPass source, double sigma, Vector3 luminance, float exposure) =>
        (luminance / (Metering.MiddleGray * float.Exp2(-exposure))) switch {
            var weights => new PixelPass.Filtered(
                new PixelPass.Point(source, ColorTransform.Of([
                    new ColorTransform.Affine(new Matrix4x4(weights.X, weights.X, weights.X, 0f, weights.Y, weights.Y, weights.Y, 0f, weights.Z, weights.Z, weights.Z, 0f, 0f, 0f, 0f, 1f)),
                    new ColorTransform.Range(Some((0f, 0f)), None, Clamps: true),
                    new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f),
                ])),
                new ImageFilter.Gaussian(sigma, WrapMode.Clamp)),
        };

    private static ColorTransform Offset(Matrix3x2 gain, float down) =>
        ColorTransform.Of([
            new ColorTransform.Range(Some((0f, -1f)), Some((1f, 1f)), Clamps: false),
            new ColorTransform.Affine(new Matrix4x4(gain.M11, gain.M12, 0f, 0f, down * gain.M21, down * gain.M22, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)),
        ]);

    private static Fin<PixelPass> Fit(PixelFrame image, Option<ShortSideLength> tile, PixelExtent extent) =>
        tile.Match(
            Some: length => length.Pixels(extent) switch {
                var height => PixelExtent.Validated(int.Max(1, (int)double.Round(image.Extent.Width * height / image.Extent.Height, MidpointRounding.ToEven)), int.Max(1, (int)double.Round(height, MidpointRounding.ToEven)))
                    .Map(size => (PixelPass)new PixelPass.Generated(extent, new ProceduralField.Tiled(Resize(image, size), None))),
            },
            None: () => Fin.Succ(Resize(image, extent)));

    private static PixelPass Resize(PixelFrame image, PixelExtent extent) =>
        new PixelPass.Filtered(new PixelPass.Image(new ImageSource.Frame(image)), new ImageFilter.Scale(extent, Sampling.Linear));
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonPolymorphic]
[JsonDerivedType(typeof(Raindrops), nameof(Raindrops))]
[JsonDerivedType(typeof(Blocks), nameof(Blocks))]
[JsonDerivedType(typeof(Canvas), nameof(Canvas))]
[JsonDerivedType(typeof(Frosted), nameof(Frosted))]
[JsonDerivedType(typeof(TinyLens), nameof(TinyLens))]
public abstract partial record GlassSurface {

    // --- [REFRACTION]

    public PixelPass Pass(
        PixelPass input, PixelExtent extent, ShortSideLength scale, float strength, ShortSideLength smoothness, Option<ShortSideLength> blur, float held, HashSeed seed, Sampling sampling, WrapMode wrap) =>
        new PixelPass.Generated(extent, new ProceduralField.Surface(this, scale, held, seed)) switch {
            var surface => new PixelPass.Composited(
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
                new Compositing(BlendingMode.Normal, 1f, [], PixelAlphaCompositionMode.SrcOver)),
        };

    // --- [CASES]

    public sealed record Raindrops(float Density, float Size, float Variation, float Softness, float Lens, float Trails, Angle Direction, float Fall) : GlassSurface;

    public sealed record Blocks : GlassSurface;

    public sealed record Canvas : GlassSurface;

    public sealed record Frosted(Octaves Octaves) : GlassSurface;

    public sealed record TinyLens : GlassSurface;
}
