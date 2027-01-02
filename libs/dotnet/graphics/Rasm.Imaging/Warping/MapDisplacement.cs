using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MapReading {
    public static readonly MapReading Gradient = new(Preset.Key());
    public static readonly MapReading Luma = new(Preset.Key());
    public static readonly MapReading Offsets = new(Preset.Key());
    public static readonly MapReading Coordinates = new(Preset.Key());
    public static readonly MapReading Motion = new(Preset.Key());
    public static readonly MapReading Delay = new(Preset.Key());
}

public sealed record MapDisplacement(
    MapReading Reading) : IEffect<MapDisplacement> {
    public static MapDisplacement Default { get; } = new(MapReading.Gradient) { Field = CoverageSource.Clouds.Default, Amount = new(0.035f) };

    public Option<string> Source { get; init; }
    public Option<Clip> Clip { get; init; }
    public FlowSettings Flow { get; init; } = FlowSettings.Default;
    public NodaTime.Duration Span { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public Coverage Field { get; init; } = Coverage.Whole;
    public Vector2 Amount { get; init; }
    public Angle Rotation { get; init; } = Angle.Zero;
    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(28.8d));
    public Option<ShortSideLength> TileSize { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public bool Idle => Reading.Map(gradient: Unmoved, luma: Unmoved, offsets: Unmoved, coordinates: false, motion: Unmoved, delay: Span <= NodaTime.Duration.Zero);
    private bool Unmoved => Amount == Vector2.Zero;

    public EffectNeeds Needs
        => Reading == MapReading.Motion || Reading == MapReading.Delay
            ? new EffectNeeds { Time = true, Shot = Reading == MapReading.Delay && Clip.IsNone, Clips = Clip.Map(static clip => clip.Source).ToSeq() }
                + (Reading == MapReading.Delay ? Field.Needs : EffectNeeds.None)
            : Source.Map(static path => new EffectNeeds { Images = [path] }).IfNone(() => Field.Needs);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorEncoding.Linear(context.Working);
        Matrix3x2 gain = Matrix3x2.CreateScale(-Amount) * Matrix3x2.CreateRotation(-(float)Rotation.Radians);
        return Reading.Switch(
                gradient: Lit, luma: Lit, offsets: Lit,
                coordinates: Coordinates, motion: Motion, delay: Delayed)
            .Map(warp => (warp with { Sampler = Sampler }).Result);

        Fin<Warp> Coordinates() => Source.ToFin(Fault.Of(ImagingReason.Missing, Reading)).Bind(context.Image)
            .Map(static frame => new Warp(new WarpMap.Places(Picture.Of(frame.As(new PixelContent.Values())), Upward: true)));

        Fin<Warp> Motion() => Clip.ToFin(Fault.Of(ImagingReason.Missing, Reading)).Bind(clip => context.Clip(clip).Bind(held =>
            clip.At(context, held).Match(Some: shown => Followed(held, shown.Index, (float)shown.Pace), None: static () => Warp.Unmoved)));

        Fin<Warp> Delayed() {
            double rate = context.Rate;
            NodaTime.Duration now = context.Time.IfNone(NodaTime.Duration.Zero);
            int count = int.Max(1, int.CreateSaturating(double.Round(Span.TotalSeconds * rate, MidpointRounding.ToEven)));
            return from movie in Clip.Traverse(clip => context.Clip(clip).Map(held => (Clip: clip, Frames: held))).As()
                   let times = toSeq(Range(1, count)).Map(back => NodaTime.Duration.Max(now - NodaTime.Duration.FromSeconds(back / rate), NodaTime.Duration.Zero))
                   from earlier in times.Traverse(time => movie.Match(
                       Some: held => held.Clip.At(context with { Time = time }, held.Frames).ToFin(Fault.Of(ImagingReason.NoSamples, (held.Clip.Source, time)))
                           .Map(shown => held.Frames.Picture(shown.Index).Covering(held.Frames.Extent, context.Extent)),
                       None: () => context.At(time).Map(static held => held.Input))).As()
                   from place in Field.Plane(input, context)
                   select new Warp(place.Match<WarpMap>(
                       Some: back => new WarpMap.Offsets(back, default(Matrix4x4) with { M13 = count, M44 = 1f }),
                       None: () => new WarpMap.Homography(Matrix4x4.Identity with { M43 = count }))) { Earlier = earlier.Strict() };
        }

        Fin<Warp> Lit() {
            double softness = Reading == MapReading.Offsets ? 0d : (float)Softness;
            int step = int.Clamp(int.CreateSaturating(softness * context.Canvas.ShortSide / 2d), 1, int.Max(1, context.Extent.ShortSide / 2));
            Resampling sampling = step is 1 ? Resampling.Linear : Resampling.Lanczos;
            return from image in Source.Traverse(context.Image).As()
                   from place in image.IsSome ? Option<Picture>.None : Field.Plane(input, context)
                   from extent in PixelExtent.Validated(context.Extent.Width / step, context.Extent.Height / step)
                   let plane = image.Match(Some: frame => Fitted(frame, extent), None: () => place.Match(
                       Some: held => new Picture.Filtered(held, new ImageFilter.Scale(extent, sampling)), None: () => input.Scaled(context.Extent, extent, sampling)))
                   let level = image.Map(static frame => frame.Content).IfNone(plane.Content) is PixelContent.Values ? plane.Opaque : plane.Straight
                   select new Warp(Reading == MapReading.Gradient
                       ? new WarpMap.Slopes(Relief(level, extent), gain * -float.Max(1f / extent.ShortSide, (float)(double.Sqrt(double.Tau) * softness)))
                       : Reading == MapReading.Luma ? Centered(Relief(level, extent), 1f) : Centered(level, -1f));

            Picture Fitted(PixelFrame frame, PixelExtent extent) {
                Picture pixels = Reading == MapReading.Offsets ? Picture.Of(frame) : Picture.Of(frame, light);
                return TileSize.Filter(static length => length > 0f).Match(
                    Some: length => new Picture.Pattern(extent, Patterns.Field.Tiled(pixels, new Vector2((float)length * frame.Extent.Width / frame.Extent.Height, length))) { Stated = pixels.Content },
                    None: () => Reading == MapReading.Offsets ? pixels : pixels.Scaled(frame.Extent, extent, sampling));
            }

            Picture Relief(Picture plane, PixelExtent extent) {
                Vector3 weights = context.Working.Luminance * (float.Exp2((float)context.Exposure) / Metering.MiddleGray);
                Picture height = CoverageSource.ProjectedLevel(plane, weights,
                    new ColorTransform.Range(Some((0f, 0f)), None),
                    new ColorTransform.ToneCurve(ToneCurveShape.Reinhard.Unbounded, 0f, context.Working));
                return height.Blurred(softness * extent.ShortSide, WrapMode.Clamp);
            }

            WarpMap Centered(Picture offsets, float down)
                => new WarpMap.Offsets(offsets, (Matrix4x4.CreateScale(2f, 2f * down, 0f) with { Translation = new(-1f, -down, 0f) }) * new Matrix4x4(gain));
        }

        Fin<Warp> Followed(PictureSequence held, int index, float pace) {
            Picture motion = new Picture.Generated(held.Extent, new OpticalFlow(held.Picture(index), held.Picture(held.Count.Fold(index + 1, static (next, count) => int.Min(next, count - 1))), Flow));
            Picture trusted = new Picture.Positional(motion.WithAlpha(motion, ChannelSource.SourceBlue), new PositionalOperation.AlphaConversion(AlphaConvention.Associated)).Opaque;
            Picture smooth = trusted.Blurred(Softness.Pixels(held.Extent), WrapMode.Clamp);
            return new Warp(new WarpMap.Offsets(smooth, new Matrix4x4(gain * Matrix3x2.CreateScale(pace / held.Extent.ShortSide)) with { M33 = 0f }));
        }
    }
}
