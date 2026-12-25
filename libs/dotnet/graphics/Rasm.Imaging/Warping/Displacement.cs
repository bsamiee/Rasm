using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MapReading {
    public static readonly MapReading Gradient = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Gradient)));
    public static readonly MapReading Luma = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luma)));
    public static readonly MapReading Offsets = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Offsets)));

    public CoordinateMap Coordinates(
        PixelPass input, PixelExtent extent, Option<PixelFrame> map, Option<ShortSideLength> tile, ShortSideLength softness, Vector2 amount, float rotation,
        Gamut working, float exposure, Sampling sampling, WrapMode wrap) {
        PixelPass plane = map.Match(Some: image => {
            PixelPass pixels = this == Offsets ? PixelPass.Of(image) : PixelPass.Of(image, new ColorEncoding(working, new Transfer.Linear()));
            PixelPass fitted = tile.Filter(static length => length > 0f).Match(
                Some: length => new PixelPass.Generated(extent, new ProceduralField.Tiled(
                    pixels, Matrix3x2.CreateScale((float)(image.Extent.Height / length.Pixels(extent))), None)),
                None: () => image.Extent == extent ? pixels : new PixelPass.Filtered(pixels, new ImageFilter.Scale(extent, Sampling.Linear)));
            return image.Content is PixelContent.Values ? fitted.Opaque : fitted.Straight;
        }, None: () => input.Content is PixelContent.Values ? input.Opaque : input.Straight);
        double sigma = softness.Pixels(extent);
        Matrix3x2 gain = Matrix3x2.CreateScale(-amount * extent.ShortSide) * Matrix3x2.CreateRotation(-rotation);
        return Switch(
            gradient: () => new CoordinateMap.Gradient(Relief(), gain * -float.Max(EdgeOperator.Sobel.Gain, (float)(double.Sqrt(double.Tau) * sigma / 8d)), None, sampling, (wrap, wrap)),
            luma: () => Shifted(Relief(), 1f),
            offsets: () => Shifted(plane, -1f));

        CoordinateMap Shifted(PixelPass source, float down)
            => new CoordinateMap.Offsets(source, (Matrix4x4.CreateScale(2f, 2f * down, 0f) with { Translation = new(-1f, -down, 0f) }) * new Matrix4x4(gain), sampling, (wrap, wrap));

        PixelPass Relief() {
            Vector3 weights = working.Luminance * (float.Exp2(exposure) / Metering.MiddleGray);
            PixelPass height = new PixelPass.Point(plane, ColorTransform.Of([
                new ColorTransform.Affine(Gamut.Columns(axis => new Vector3(Vector3.Dot(weights, axis)))),
                new ColorTransform.Range(Some((0f, 0f)), None),
                new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f),
            ]));
            return sigma is 0d ? height : new PixelPass.Filtered(height, new ImageFilter.Gaussian(sigma, WrapMode.Clamp));
        }
    }
}

[JsonDerivedType(typeof(Raindrops), nameof(Raindrops))]
[JsonDerivedType(typeof(Blocks), nameof(Blocks))]
[JsonDerivedType(typeof(Canvas), nameof(Canvas))]
[JsonDerivedType(typeof(Frosted), nameof(Frosted))]
[JsonDerivedType(typeof(TinyLens), nameof(TinyLens))]
public closed record GlassSurface {
    public sealed record Raindrops(
        Scatter Elements,
        [property: Description("Fall in short sides per second")] float Fall = 0.015f,
        [property: Range(0f, 1f)] float Variation = 0.3f,
        [property: Range(0f, 1f)] float Softness = 0.15f,
        float Lens = 2f,
        [property: Range(0f, 1f)] float Trails = 0.3f,
        [property: Description("Trail length in drop radii")][property: Range(1f, float.MaxValue)] float Length = 2.5f) : GlassSurface {
        public Angle Direction { get; init; } = Angle.FromDegrees(-90);

        public static Raindrops Default { get; } = new(new Scatter(ShortSideLength.Create(0.027f), ShortSideLength.Create(0.0045f)) {
            Density = 0.7f, Levels = 3, Sizes = Distribution.PerLevel(1f, 3), Evenness = 0.3f, Life = Some(NodaTime.Duration.FromSeconds(6)),
        });
    }

    public sealed record Blocks : GlassSurface;

    public sealed record Canvas : GlassSurface;

    public sealed record Frosted(Octaves Octaves) : GlassSurface;

    public sealed record TinyLens : GlassSurface;
}
