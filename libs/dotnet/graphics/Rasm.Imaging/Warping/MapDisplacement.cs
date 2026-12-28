using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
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
    public static readonly MapReading Coordinates = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Coordinates)));
    public static readonly MapReading Motion = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Motion)));
}

public sealed record MapDisplacement(
    [property: Description("What a picture says: slopes or levels of its light, ways to move, places as an ST map holds them, or the motion from it to the one that follows")]
    MapReading Reading) : IEffect<MapDisplacement> {
    public Option<string> Source { get; init; }
    [Description("Next frame of the clip whose motion moves the picture")] public Option<string> Following { get; init; }

    [Description("Light that moves the picture where no source is named, and the picture's own where this is whole")]
    public Coverage Field { get; init; } = Coverage.Whole;
    [Description("Short sides a whole step of light moves the picture, or times the motion of a clip moves it")] public Vector2 Amount { get; init; }
    public Angle Rotation { get; init; } = Angle.Zero;
    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
    public Option<ShortSideLength> TileSize { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static MapDisplacement Default { get; } = new(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public bool Idle => Amount == Vector2.Zero && Reading != MapReading.Coordinates;

    public EffectNeeds Needs => Source.IsSome ? new() { Images = Source.ToSeq() + Following.ToSeq() } : Field.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        Matrix3x2 gain = Matrix3x2.CreateScale(-Amount) * Matrix3x2.CreateRotation(-(float)Rotation.Radians);
        return Reading.Switch(
                gradient: Lit, luma: Lit, offsets: Lit,
                coordinates: () => Named(Source).Map(WarpMap (frame) => new WarpMap.Places(Picture.Of(frame.As(new PixelContent.Values())), Upward: true)),
                motion: () => from earlier in Named(Source) from later in Named(Following) from map in Followed(earlier, later) select map)
            .Map(map => new Warp(map) { Sampler = Sampler }.Result);

        Fin<PixelFrame> Named(Option<string> path) => path.ToFin(Fault.Of(ImagingReason.Missing, Reading)).Bind(context.Image);

        Fin<WarpMap> Lit() {
            double softness = Reading == MapReading.Offsets ? 0d : (float)Softness;
            int step = int.Clamp(int.CreateSaturating(softness * context.Canvas.ShortSide / 2d), 1, int.Max(1, context.Extent.ShortSide / 2));
            return from image in Source.Traverse(context.Image).As()
                   from place in image.IsSome ? Option<Picture>.None : Field.Plane(input, context)
                   from extent in PixelExtent.Validated(context.Extent.Width / step, context.Extent.Height / step)
                   let plane = image.Match(Some: frame => Fitted(frame, extent), None: () => place.Map(held => Sized(held, extent)).IfNone(() => step is 1 ? input : Sized(input, extent)))
                   let level = image.Map(static frame => frame.Content).IfNone(plane.Content) is PixelContent.Values ? plane.Opaque : plane.Straight
                   select Reading == MapReading.Gradient
                       ? (WarpMap)new WarpMap.Slopes(Relief(level, extent), gain * -float.Max(1f / extent.ShortSide, (float)(double.Sqrt(double.Tau) * softness)))
                       : Reading == MapReading.Luma ? Centered(Relief(level, extent), 1f) : Centered(level, -1f);

            Picture Sized(Picture picture, PixelExtent extent) => new Picture.Filtered(picture, new ImageFilter.Scale(extent, step is 1 ? Sampling.Linear : Sampling.Lanczos));

            Picture Fitted(PixelFrame frame, PixelExtent extent) {
                Picture pixels = Reading == MapReading.Offsets ? Picture.Of(frame) : Picture.Of(frame, light);
                return TileSize.Filter(static length => length > 0f).Match(
                    Some: length => new Picture.Generated(extent, new ProceduralField.Tiled(pixels, Matrix3x2.CreateScale((float)(frame.Extent.Height / length.Pixels(extent))), None)),
                    None: () => Reading == MapReading.Offsets || frame.Extent == extent ? pixels : Sized(pixels, extent));
            }

            Picture Relief(Picture plane, PixelExtent extent) {
                Vector3 weights = context.Working.Luminance * (float.Exp2((float)context.Exposure) / Metering.MiddleGray);
                Picture height = new Picture.Point(plane, ColorTransform.Of([
                    new ColorTransform.Affine(Gamut.Columns(axis => new Vector3(Vector3.Dot(weights, axis)))),
                    new ColorTransform.Range(Some((0f, 0f)), None),
                    new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0f, context.Working),
                ]));
                return softness is 0d ? height : new Picture.Filtered(height, new ImageFilter.Gaussian(softness * extent.ShortSide, WrapMode.Clamp));
            }

            WarpMap Centered(Picture offsets, float down)
                => new WarpMap.Offsets(offsets, (Matrix4x4.CreateScale(2f, 2f * down, 0f) with { Translation = new(-1f, -down, 0f) }) * new Matrix4x4(gain));
        }

        Fin<WarpMap> Followed(PixelFrame earlier, PixelFrame later)
            => Fault.Unless(earlier.Extent == later.Extent, ImagingReason.Mismatch, (Source, Following)).Map(WarpMap (_) => {
                Picture motion = new Picture.Generated(earlier.Extent, new Reprojection.Flow(Picture.Of(earlier, light), Picture.Of(later, light), FlowSettings.Default));
                Picture trusted = new Picture.Positional(new Picture.Positional(motion, new PositionalOperation.Channels(
                    motion, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceBlue)), new PositionalOperation.Premultiply()).Opaque;
                Picture smooth = (float)Softness is 0f ? trusted : new Picture.Filtered(trusted, new ImageFilter.Gaussian(Softness.Pixels(earlier.Extent), WrapMode.Clamp));
                return new WarpMap.Offsets(smooth, new Matrix4x4(gain * Matrix3x2.CreateScale(1f / earlier.Extent.ShortSide)) with { M33 = 0f });
            });
    }
}
