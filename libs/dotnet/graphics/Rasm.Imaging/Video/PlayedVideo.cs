using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PARTS]

public sealed partial record VideoCamera {
    static Option<string> INamedValues<VideoCamera>.Described(VideoCamera value) => value == VideoPath.Default.Camera ? nameof(None) : None;
}

public sealed partial record VideoPatch {
    static Option<string> INamedValues<VideoPatch>.Described(VideoPatch value) => value == VideoLink.Default.Patch ? nameof(None) : None;
}

public sealed partial record VideoChannel {
    static Option<string> INamedValues<VideoChannel>.Described(VideoChannel value) => value == VideoLink.Default.Channel ? nameof(None) : None;
}

public sealed partial record VideoTape {
    static Option<string> INamedValues<VideoTape>.Described(VideoTape value) => value == VideoLink.Default.Tape ? nameof(None) : None;
}

public sealed partial record DisplayView {
    static Option<string> INamedValues<DisplayView>.Described(DisplayView value)
        => Presets.Find(preset => preset.Value with { Ambient = value.Ambient } == value).Map(static preset => preset.Title);

    public DisplayView For(Display display)
        => (display.Cells.Emission, Gamut.StandardRgb.Linear(display.Cells.Reflector)) switch {
            (0f, var returned) when float.Max(float.Max(returned.X, returned.Y), returned.Z) is > 0f and var brightest => this with { Ambient = float.Max(Ambient, 1f / brightest) },
            _ => this,
        };
}

// --- [PLAYBACK]

public sealed record PlayedVideo : IEffect<PlayedVideo>, IDomains<PlayedVideo> {
    public static Seq<DomainRule<PlayedVideo>> Domains { get; } = [
        DomainRule.Of(static (PlayedVideo state) => state.View, static state =>
            (DisplayView.Presets.Map(preset => state.Display.Fold(preset.Value, static (view, display) => view.For(display))) + state.View.ToSeq()).Distinct()),
        DomainRule.Of(static (PlayedVideo state) => state.Wall, static _ => EffectFiles.Picture),
        DomainRule.Of(static (PlayedVideo state) => state.Tile, static _ => EffectFiles.Picture),
    ];

    public static PlayedVideo Default { get; } = new() { Path = VideoPath.Vhs, Display = Video.Display.Television27Inch };

    public static Seq<Preset<PlayedVideo>> Presets { get; } =
        VideoPath.Presets.Map(static preset => preset.Map(static path => new PlayedVideo { Path = path }))
        + Video.Display.Presets.Map(static preset => preset.Map(static display => new PlayedVideo { Display = display }))
        + DisplayView.Presets.Map(static preset => preset.Map(static view => new PlayedVideo { View = view }));

    public Option<VideoPath> Path { get; init; }

    public Option<Display> Display { get; init; }

    public Option<DisplayView> View { get; init; }

    public bool Fitted { get; init; } = true;

    [Unit(DurationUnit.JulianYear)]
    [Range(0d, 1000d)]
    [Usual(0d, 1d)]
    public float Wear { get; init; }

    [MaxLength(4)]
    public Seq<Clip> Drives { get; init; }

    public Option<string> Wall { get; init; }

    public Option<string> Tile { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public bool Idle => Path.IsNone && Display.IsNone;

    public PlayedVideo Over(PlayedVideo held) {
        Option<Display> display = Display || held.Display;
        return this with {
            Path = Path || held.Path,
            Display = display,
            View = (View || held.View).Map(view => display.Fold(view, static (seen, shown) => seen.For(shown))),
            Drives = Drives.IsEmpty ? held.Drives : Drives,
            Wall = Wall || held.Wall,
            Tile = Tile || held.Tile,
        };
    }

    private Option<VideoRaster> Raster => Path.Map(static path => path.Standard.Raster).Filter(static raster => raster.Lines > 0);

    private Option<VideoRaster> Interlaced => Raster.Filter(static raster => raster.Active.Fields > 1);

    private double Rate(Shot shot) => Raster.Map(raster => double.Abs(Clock.Pace) / ((float)raster.Line.TotalSeconds * (double)raster.Lines)).IfNone(shot.Rate);

    public EffectNeeds Needs
        => Drives.Fold(Clock.Needs with { Images = Wall.ToSeq() + Tile.ToSeq(), Shot = Interlaced.IsSome || Clock.Needs.Time }, static (needs, clip) => needs + EffectNeeds.FromSettings(clip));

    public Option<EffectReach> Reach(EffectContext context) => Raster.Map(static _ => new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from room in Fault.Unless(Drives.Count <= 4, ImagingReason.Range, Drives.Count)
               from whole in context.Entire(input)
               from frame in context.Time.Filter(_ => Clock.Pace is not 0f).Bind(_ => context.Shot.Filter(static shot => !shot.Unstated).Match(
                   Some: shot => context.Number >= 0 ? Some(Streamed(Rate(shot), whole.Input, whole.Context)) : None,
                   None: () => Raster.Map(raster => Live(raster.Line * (double)raster.Lines, whole.Input, whole.Context))))
                   .IfNone(() => Frame(whole.Input, whole.Context, context).Map(static StreamFrame (alone) => alone))
               let shown = context.Generated(frame).Converted(ColorEncoding.LinearSrgb, context.Encoding)
               select Some<EffectResult>(Display.IsSome ? shown : input.Recolored(shown));

        Fin<StreamFrame> Streamed(double rate, Picture picture, EffectContext known) {
            int last = context.Time.Map(now => int.Max(PictureSequence.At(now, rate), 0)).IfNone(0);
            return StreamFrame.Keys(context, Drives, last + 1, Moment).Bind(keys => {
                return Built(last).Map(Filmed);

                Fin<PlayedFrame> Built(int number)
                    => from held in context.Ahead(context.Numbered(Moment(number)), context.Window.Map(_ => known.Extent)).BindFail(error => number == last ? (State: this, Input: picture, Context: known) : error)
                       let state = (PlayedVideo)held.State
                       from frame in state.Frame(held.Input, held.Context with { Time = Some(Moment(number)) }, context)
                       select frame with {
                           Number = number,
                           Key = keys[number],
                           Earlier = earlier => Built(earlier).Map(StreamFrame (before) => before),
                           Interval = Some(NodaTime.Duration.FromSeconds(double.Abs(state.Clock.Pace) / rate)),
                           Runs = true,
                       };
            });

            NodaTime.Duration Moment(int number) => NodaTime.Duration.FromSeconds(number / rate);
        }

        Fin<StreamFrame> Live(NodaTime.Duration period, Picture picture, EffectContext known) {
            int last = PictureSequence.At(Clock.At(known).Time, 1d / period.TotalSeconds);
            return Frame(picture, At(last), context).Map(frame => Filmed(frame with { Number = last, Period = Some(period), Earlier = number => Passed(frame, number) }));

            EffectContext At(int number) => known with { Time = Clock.When(known, number * period) };

            StreamFrame Passed(PlayedFrame frame, int number) => Clock.At(At(number)) switch { var (time, held, _) => frame with { Number = number, Time = time, Held = held } };
        }

        StreamFrame Filmed(PlayedFrame frame) => View.Exists(static view => view.Shutter > NodaTime.Duration.Zero) ? frame with { Since = Clock.At(context).Held - frame.Held } : frame;
    }

    private Fin<PlayedFrame> Frame(Picture input, EffectContext context, EffectContext drawn) {
        ColorEncoding light = ColorEncoding.LinearSrgb;
        (NodaTime.Duration time, NodaTime.Duration held, _) = Clock.At(context);
        return from drives in Drives.Traverse(Playing).As()
               from wall in Wall.Traverse(Opened).As()
               from tile in Tile.Traverse(Opened).As()
               from later in Following(context, light)
               select new PlayedFrame(this with { Display = Display.Map(display => Fitted ? Shaped(display) : display) }, input.Converted(context.Encoding, light)) {
                   Time = time, Held = held, Runs = Clock.Pace is not 0f && context.Time.IsSome,
                   Later = later, Drives = drives, Wall = wall, Tile = tile, Window = drawn.Window || Some((Extent: drawn.Canvas, Origin: Point.Empty)), Passing = Some(PixelExtent.Single),
               };

        Display Shaped(Display display)
            => display with { Screen = display.Screen with { Face = display.Screen.Face with { SizeWidth = display.Screen.Face.SizeHeight * drawn.Canvas.Width / drawn.Canvas.Height } } };

        Fin<Picture> Opened(string path) => context.Image(path).Map(file => Picture.Of(file, light));

        Fin<Picture> Playing(Clip clip)
            => context.Clip(clip).Map(held => clip.At(context, held).Map(static shown => shown.Index).Match(
                Some: index => held.Covering(index, context.Extent).Converted(ColorEncoding.Linear(context.Working), light),
                None: () => new Picture.Transformed(held.Covering(0, context.Extent), new ColorTransform.Affine(Matrix4x4.CreateScale(0f)))));
    }

    private Fin<Option<Picture>> Following(EffectContext context, ColorEncoding light)
        => (from raster in Interlaced
            from now in context.Time
            let then = context.Numbered(now + raster.Line * ((double)raster.Lines / raster.Active.Fields / (Clock.Pace is 0f ? 1d : double.Abs(Clock.Pace))))
            where then != context.Number
            select then).Traverse(context.Neighbor).As().Map(found => found.Flatten().Map(next => next.Input.Converted(next.Context.Encoding, light)));
}

public sealed record PlayedFrame(PlayedVideo Settings, Picture Picture) : StreamFrame(Picture) {
    public NodaTime.Duration Held { get; init; }

    public NodaTime.Duration Since { get; init; }

    public Option<NodaTime.Duration> Period { get; init; }

    public Option<Picture> Later { get; init; }

    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }

    public Seq<Picture> Drives { get; init; }

    public Option<Picture> Wall { get; init; }

    public Option<Picture> Tile { get; init; }
}
