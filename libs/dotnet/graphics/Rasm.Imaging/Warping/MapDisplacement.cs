using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MapReading {
    public static readonly MapReading Gradient = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Gradient)));
    public static readonly MapReading Luma = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luma)));
    public static readonly MapReading Offsets = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Offsets)));
}

public closed record MapDisplacement : IEffect<MapDisplacement> {
    public sealed record Displaced(MapReading Reading) : MapDisplacement {
        public Option<string> Source { get; init; }
        public Coverage Field { get; init; } = Coverage.Whole;
        public Vector2 Amount { get; init; }
        public Angle Rotation { get; init; } = Angle.Zero;
        public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
        public Option<ShortSideLength> TileSize { get; init; }

        internal CoordinateMap Map(Picture source, Option<PixelFrame> image, EffectContext context) {
            PixelExtent extent = context.Extent;
            Picture plane = image.Match(Some: Fitted, None: () => source.Content is PixelContent.Values ? source.Opaque : source.Straight);
            double sigma = Softness.Pixels(extent);
            Matrix3x2 gain = Matrix3x2.CreateScale(-Amount * extent.ShortSide) * Matrix3x2.CreateRotation(-(float)Rotation.Radians);
            return Reading.Switch(
                gradient: () => new CoordinateMap.Gradient(Relief(), gain * -float.Max(EdgeOperator.Sobel.Gain, (float)(double.Sqrt(double.Tau) * sigma / 8d)), Sampler),
                luma: () => Shifted(Relief(), 1f),
                offsets: () => Shifted(plane, -1f));

            CoordinateMap Shifted(Picture offsets, float down)
                => new CoordinateMap.Offsets(offsets, (Matrix4x4.CreateScale(2f, 2f * down, 0f) with { Translation = new(-1f, -down, 0f) }) * new Matrix4x4(gain), Sampler);

            Picture Fitted(PixelFrame frame) {
                Picture pixels = Reading == MapReading.Offsets ? Picture.Of(frame) : Picture.Of(frame, new ColorEncoding(context.Working, new Transfer.Linear()));
                Picture fitted = TileSize.Filter(static length => length > 0f).Match(
                    Some: length => new Picture.Generated(extent, new ProceduralField.Tiled(
                        pixels, Matrix3x2.CreateScale((float)(frame.Extent.Height / length.Pixels(extent))), None)),
                    None: () => frame.Extent == extent ? pixels : new Picture.Filtered(pixels, new ImageFilter.Scale(extent, Sampling.Linear)));
                return frame.Content is PixelContent.Values ? fitted.Opaque : fitted.Straight;
            }

            Picture Relief() {
                Vector3 weights = context.Working.Luminance * (float.Exp2((float)context.Exposure) / Metering.MiddleGray);
                Picture height = new Picture.Point(plane, ColorTransform.Of([
                    new ColorTransform.Affine(Gamut.Columns(axis => new Vector3(Vector3.Dot(weights, axis)))),
                    new ColorTransform.Range(Some((0f, 0f)), None),
                    new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f, context.Working),
                ]));
                return sigma is 0d ? height : new Picture.Filtered(height, new ImageFilter.Gaussian(sigma, WrapMode.Clamp));
            }
        }
    }

    public sealed record Coordinates(string Source) : MapDisplacement;

    public Sampler Sampler { get; init; } = Sampler.Default;

    public static MapDisplacement Default { get; } = new Displaced(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public bool Idle => this is Displaced { Amount: { X: 0f, Y: 0f } };

    public EffectNeeds Needs
        => this switch {
            Coordinates coordinates => new() { Images = [coordinates.Source] },
            Displaced displaced => displaced.Source.Match(Some: static path => new EffectNeeds { Images = [path] }, None: () => displaced.Field.Needs),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this switch {
            Displaced displaced =>
                from image in displaced.Source.Traverse(context.Image).As()
                from field in image.IsSome ? Option<Picture>.None : displaced.Field.Plane(input, context)
                let source = field.Map(Picture (plane) => new Picture.Filtered(plane, new ImageFilter.Scale(context.Extent, Sampling.Linear))).IfNone(input)
                select Some<EffectResult>(new EffectResult.Movement(displaced.Map(source, image, context))),
            Coordinates { Source: var source } => context.Image(source).Map(frame => Some<EffectResult>(new EffectResult.Movement(
                new CoordinateMap.STMap(Picture.Of(frame.As(new PixelContent.Values())), Sampler)))),
        };
}
