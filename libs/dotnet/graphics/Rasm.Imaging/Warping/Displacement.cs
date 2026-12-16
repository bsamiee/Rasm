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

    public CoordinateMap Coordinates(
        PixelPass input, PixelExtent extent, Option<PixelFrame> map, Option<ShortSideLength> tile, ShortSideLength softness, Vector2 amount, float rotation, Gamut working, float exposure,
        Sampling sampling, WrapMode wrap) {
        PixelPass plane = map.Match(Some: image => {
            PixelPass pixels = this == Offsets ? PixelPass.Of(image) : PixelPass.Of(image, new ColorEncoding(working, new Transfer.Linear()));
            return tile.Filter(static length => (float)length > 0f).Match<PixelPass>(
                Some: length => new PixelPass.Generated(extent, new ProceduralField.Tiled(
                    pixels, Matrix3x2.CreateScale((float)(image.Extent.Height / length.Pixels(extent))), None)),
                None: () => image.Extent == extent ? pixels : new PixelPass.Filtered(pixels, new ImageFilter.Scale(extent, Sampling.Linear)));
        }, None: () => input).Straight;
        double sigma = softness.Pixels(extent);
        Matrix3x2 gain = Matrix3x2.CreateScale(-amount * extent.ShortSide) * Matrix3x2.CreateRotation(-rotation);
        return Switch(
            (Plane: plane, Gain: gain, Sigma: sigma, Working: working, Exposure: exposure, Sampling: sampling, Wrap: (wrap, wrap)),
            gradient: static state => (CoordinateMap)new CoordinateMap.Gradient(
                Relief(state.Plane, state.Working, state.Exposure, state.Sigma), state.Gain * (float)(-double.Sqrt(double.Tau) * state.Sigma / 8d), None, state.Sampling, state.Wrap),
            luma: static state => new CoordinateMap.Offsets(
                Relief(state.Plane, state.Working, state.Exposure, state.Sigma), Offset(state.Gain, 1f), state.Sampling, state.Wrap),
            offsets: static state => new CoordinateMap.Offsets(state.Plane, Offset(state.Gain, -1f), state.Sampling, state.Wrap));
    }

    private static PixelPass Relief(PixelPass plane, Gamut working, float exposure, double sigma) {
        Vector3 weights = working.Luminance * (float.Exp2(exposure) / Metering.MiddleGray);
        PixelPass height = new PixelPass.Point(plane, ColorTransform.Of([
            new ColorTransform.Affine(Gamut.Columns(axis => new Vector3(Vector3.Dot(weights, axis)))),
            new ColorTransform.Range(Some((0f, 0f)), None),
            new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f),
        ]));
        return sigma is 0d ? height : new PixelPass.Filtered(height, new ImageFilter.Gaussian(sigma, WrapMode.Clamp));
    }

    private static Matrix4x4 Offset(Matrix3x2 gain, float down) => Matrix4x4.CreateScale(2f, 2f * down, 0f) * Matrix4x4.CreateTranslation(-1f, -down, 0f) * new Matrix4x4(gain);
}

[JsonDerivedType(typeof(Raindrops), nameof(Raindrops))]
[JsonDerivedType(typeof(Blocks), nameof(Blocks))]
[JsonDerivedType(typeof(Canvas), nameof(Canvas))]
[JsonDerivedType(typeof(Frosted), nameof(Frosted))]
[JsonDerivedType(typeof(TinyLens), nameof(TinyLens))]
public closed record GlassSurface {

    // --- [REFRACTION]

    public bool Falls => this is Raindrops { Fall: not 0f };

    public PixelPass Pass(
        PixelPass input, PixelExtent extent, ShortSideLength scale, float strength, ShortSideLength smoothness, Option<ShortSideLength> blur, float time, HashSeed seed, Sampling sampling, WrapMode wrap) {
        PixelPass.Generated surface = new(extent, new ProceduralField.Surface(this, scale, Falls ? time : 0f, seed));
        PixelPass slope = smoothness.Pixels(extent) switch {
            0d => surface,
            var sigma => new PixelPass.Filtered(surface, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)),
        };
        CoordinateMap.Gradient map = new(slope, Matrix3x2.CreateScale((float)(-strength * scale.Pixels(extent) * extent.ShortSide / 8d)), Some<PixelPass>(surface), sampling, (wrap, wrap));
        PixelPass light = blur.Filter(static length => (float)length > 0f)
            .Fold(input, (source, length) => new PixelPass.Filtered(source, new ImageFilter.Gaussian(length.Pixels(extent), WrapMode.Clamp)));
        return BlendingMode.Normal.Composite(input, light.Through(map), 1f, []);
    }

    // --- [CASES]

    public sealed record Raindrops(float Density, float Size, float Variation, float Softness, float Lens, float Trails, Angle Direction, float Fall) : GlassSurface;

    public sealed record Blocks : GlassSurface;

    public sealed record Canvas : GlassSurface;

    public sealed record Frosted(Octaves Octaves) : GlassSurface;

    public sealed record TinyLens : GlassSurface;
}
