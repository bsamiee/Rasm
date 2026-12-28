using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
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
    public static readonly MapReading Delay = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Delay)));
}

public sealed record MapDisplacement(
    [property: Description("What a picture says: slopes or levels of its light, ways to move, places as an ST map holds them, the motion of a clip, or how far back in time each place shows")]
    MapReading Reading) : IEffect<MapDisplacement> {
    public Option<string> Source { get; init; }
    [Description("Clip whose motion moves the picture, or whose earlier pictures a delay shows. A delay without one shows the shot itself")] public Option<Clip> Clip { get; init; }
    [Description("How far back a delay shows where the field is whole")] public NodaTime.Duration Span { get; init; } = NodaTime.Duration.FromMilliseconds(500);

    [Description("Light that moves the picture where no source is named, and the picture's own where this is whole")]
    public Coverage Field { get; init; } = Coverage.Whole;
    [Description("Short sides a whole step of light moves the picture, or times the motion of a clip moves it")] public Vector2 Amount { get; init; }
    public Angle Rotation { get; init; } = Angle.Zero;
    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
    public Option<ShortSideLength> TileSize { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static MapDisplacement Default { get; } = new(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public bool Idle => Reading.Map(gradient: Unmoved, luma: Unmoved, offsets: Unmoved, coordinates: false, motion: Unmoved, delay: Span <= NodaTime.Duration.Zero);

    private bool Unmoved => Amount == Vector2.Zero;

    private bool Timed => Reading == MapReading.Motion || Reading == MapReading.Delay;

    public EffectNeeds Needs
        => (Timed, Source.IsSome) switch {
            (true, _) => Clip.Fold(new EffectNeeds { Time = true, Shot = Reading == MapReading.Delay && Clip.IsNone }, static (needs, clip) => needs + new EffectNeeds { Clips = [clip.Path] })
                + (Reading == MapReading.Delay ? Field.Needs : EffectNeeds.None),
            (false, true) => new() { Images = Source.ToSeq() },
            (false, false) => Field.Needs,
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        Matrix3x2 gain = Matrix3x2.CreateScale(-Amount) * Matrix3x2.CreateRotation(-(float)Rotation.Radians);
        return Reading.Switch(
                gradient: Lit, luma: Lit, offsets: Lit,
                coordinates: () => Source.ToFin(Fault.Of(ImagingReason.Missing, Reading)).Bind(context.Image)
                    .Map(static frame => new Warp(new WarpMap.Places(Picture.Of(frame.As(new PixelContent.Values())), Upward: true))),
                motion: () => Clip.ToFin(Fault.Of(ImagingReason.Missing, Reading)).Bind(clip => context.Clip(clip).Bind(held =>
                    clip.At(context, held).Match(Some: shown => Followed(held, shown.Index, (float)shown.Pace), None: static () => Fin.Succ(Warp.Unmoved)))),
                delay: Delayed)
            .Map(warp => (warp with { Sampler = Sampler }).Result);

        Fin<Warp> Delayed() {
            double rate = context.Shot.Map(static shot => shot.Rate).IfNone(Files.Clip.PicturesPerSecond);
            NodaTime.Duration now = context.Time.IfNone(NodaTime.Duration.Zero);
            int count = int.Max(1, int.CreateSaturating(double.Round(Span.TotalSeconds * rate)));
            return from earlier in toSeq(Range(1, count)).Traverse(back => Before(NodaTime.Duration.Max(now - NodaTime.Duration.FromSeconds(back / rate), NodaTime.Duration.Zero))).As()
                   from place in Field.Plane(input, context)
                   select new Warp(place.Match<WarpMap>(
                       Some: back => new WarpMap.Offsets(back, default(Matrix4x4) with { M13 = count, M44 = 1f }),
                       None: () => new WarpMap.Homography(Matrix4x4.Identity with { M43 = count }))) { Earlier = earlier.Strict() };

            Fin<Picture> Before(NodaTime.Duration time)
                => Clip.Match(
                    Some: clip => context.Clip(clip).Bind(held => clip.At(context with { Time = time }, held).ToFin(Fault.Of(ImagingReason.NoSamples, (clip.Path, time)))
                        .Map(shown => held.Extent == context.Extent ? held.Picture(shown.Index) : new Picture.Filtered(held.Picture(shown.Index), new ImageFilter.Scale(context.Extent, Sampling.Lanczos)))),
                    None: () => context.At(time).Map(static held => held.Input));
        }

        Fin<Warp> Lit() {
            double softness = Reading == MapReading.Offsets ? 0d : (float)Softness;
            int step = int.Clamp(int.CreateSaturating(softness * context.Canvas.ShortSide / 2d), 1, int.Max(1, context.Extent.ShortSide / 2));
            return from image in Source.Traverse(context.Image).As()
                   from place in image.IsSome ? Option<Picture>.None : Field.Plane(input, context)
                   from extent in PixelExtent.Validated(context.Extent.Width / step, context.Extent.Height / step)
                   let plane = image.Match(Some: frame => Fitted(frame, extent), None: () => place.Map(held => Sized(held, extent)).IfNone(() => step is 1 ? input : Sized(input, extent)))
                   let level = image.Map(static frame => frame.Content).IfNone(plane.Content) is PixelContent.Values ? plane.Opaque : plane.Straight
                   select new Warp(Reading == MapReading.Gradient
                       ? new WarpMap.Slopes(Relief(level, extent), gain * -float.Max(1f / extent.ShortSide, (float)(double.Sqrt(double.Tau) * softness)))
                       : Reading == MapReading.Luma ? Centered(Relief(level, extent), 1f) : Centered(level, -1f));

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

        Fin<Warp> Followed(PictureSequence held, int index, float pace) {
            Picture motion = new Picture.Generated(held.Extent, new Reprojection.Flow(held.Picture(index), held.Picture(held.Count.Fold(index + 1, static (next, count) => int.Min(next, count - 1))), FlowSettings.Default));
            Picture trusted = new Picture.Positional(new Picture.Positional(motion, new PositionalOperation.Channels(
                motion, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceBlue)), new PositionalOperation.Premultiply()).Opaque;
            Picture smooth = (float)Softness is 0f ? trusted : new Picture.Filtered(trusted, new ImageFilter.Gaussian(Softness.Pixels(held.Extent), WrapMode.Clamp));
            return new Warp(new WarpMap.Offsets(smooth, new Matrix4x4(gain * Matrix3x2.CreateScale(pace / held.Extent.ShortSide)) with { M33 = 0f }));
        }
    }
}
