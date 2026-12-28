using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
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

    [Description("This view of a display, in a room bright enough to see one that gives no light")]
    public DisplayView For(Display display)
        => (display.Cells.Emission, Gamut.StandardRgb.Linear(display.Cells.Reflector)) switch {
            (0f, var returned) when float.Max(float.Max(returned.X, returned.Y), returned.Z) is > 0f and var brightest => this with { Ambient = float.Max(Ambient, 1f / brightest) },
            _ => this,
        };
}

// --- [PLAYBACK]

[Description("A picture sent through a camera, wires, tapes and a set, shown on a display and looked at. A tube behind a path draws the lines, fields and rate of the signal")]
public sealed record PlayedVideo : IEffect<PlayedVideo>, IDomains<PlayedVideo> {
    public static Seq<DomainRule<PlayedVideo>> Domains { get; } = [
        DomainRule.Of(static (PlayedVideo state) => state.View, static state =>
            (DisplayView.Presets.Map(preset => state.Display.Fold(preset.Value, static (view, display) => view.For(display))) + state.View.ToSeq()).Distinct()),
        DomainRule.Of(static (PlayedVideo state) => state.Wall, static _ => EffectFiles.Picture),
        DomainRule.Of(static (PlayedVideo state) => state.Tile, static _ => EffectFiles.Picture),
    ];

    public static PlayedVideo Default { get; } = new() { Path = VideoPath.Vhs, Display = Video.Display.Television27Inch };

    [Description("Every path, every display and every view by itself. One put over a video in use leaves its other parts as they are")]
    public static Seq<Preset<PlayedVideo>> Presets { get; } =
        VideoPath.Presets.Map(static preset => preset.Map(static path => new PlayedVideo { Path = path }))
        + Video.Display.Presets.Map(static preset => preset.Map(static display => new PlayedVideo { Display = display }))
        + DisplayView.Presets.Map(static preset => preset.Map(static view => new PlayedVideo { View = view }));

    [Description("Camera, wires, tapes and set the picture passes, with what bends the signal between them. Omit to hand the picture to the display as it is")]
    public Option<VideoPath> Path { get; init; }

    [Description("Tube, panel, LED wall, sheet of electronic paper or projector that shows it. Omit for the light of the set alone")]
    public Option<Display> Display { get; init; }

    [Description("Eye or camera before the display, its shutter and the light of the room. Omit to see the whole picture straight on")]
    public Option<DisplayView> View { get; init; }

    [Description("Gives the face the shape of the picture, off to keep the size of the display")]
    public bool Fitted { get; init; } = true;

    [Description("Time each picture stands on the face, which wears it"), Unit(DurationUnit.JulianYear), Range(0d, 1000d), Usual(0d, 1d)]
    public float Wear { get; init; }

    [Description("Clips or pictures that drive links, each by the number a link names"), MaxLength(4)]
    public Seq<Clip> Drives { get; init; }

    [Description("Wall a projector shines on, seen as the view sees it")]
    public Option<string> Wall { get; init; }

    [Description("One tile of the mask, the share of each color it passes, in place of the openings of the display")]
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

    [Description("Pictures its stream takes in a second of the shot: one for each frame of the signal, and of the shot where no signal leads to the display")]
    private double Rate(Shot shot) => Raster.Map(raster => double.Abs(Clock.Pace) / ((float)raster.Line.TotalSeconds * (double)raster.Lines)).IfNone(shot.Rate);

    public EffectNeeds Needs
        => Drives.Fold(Clock.Needs with { Images = Wall.ToSeq() + Tile.ToSeq(), Shot = Interlaced.IsSome || Clock.Needs.Time }, static (needs, clip) => needs + EffectNeeds.FromSettings(clip));

    [Description("A signal holds no more than the small copy of the whole picture beside a window, so a window needs nothing around it. A display without one can show more, and is drawn whole")]
    public Option<EffectReach> Reach(EffectContext context) => Raster.Map(static _ => new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from room in Fault.Unless(Drives.Count <= 4, ImagingReason.Range, Drives.Count)
               from whole in context.Entire(input)
               from frame in context.Time.Filter(_ => Clock.Pace is not 0f).Bind(_ => context.Shot.Filter(static shot => !shot.Unstated).Match(
                   Some: shot => context.Number >= 0 ? Some(Streamed(Rate(shot), whole.Input, whole.Context)) : None,
                   None: () => Raster.Map(raster => Live(raster.Line * (double)raster.Lines, whole.Input, whole.Context))))
                   .IfNone(() => Frame(whole.Input, whole.Context, context).Map(static StreamFrame (alone) => alone))
               let shown = context.Field(frame).Converted(ColorEncoding.LinearSrgb, context.Encoding)
               select Some<EffectResult>(Display.IsSome ? shown : input.Recolored(shown));

        Fin<StreamFrame> Streamed(double rate, Picture picture, EffectContext known) {
            int last = context.Time.Map(now => int.Max(PictureSequence.At(now, rate), 0)).IfNone(0);
            return StreamFrame.Keys(context, Drives, last + 1, Moment).Bind(keys => {
                return Built(last).Map(Filmed);

                Fin<PlayedFrame> Built(int number)
                    => from held in context.Ahead(context.Numbered(Moment(number)), context.Window.Map(_ => known.Extent)).BindFail(error => number == last ? (State: (IEffect)this, Input: picture, Context: known) : error)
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

    [Description("One frame of the whole picture on its way, to be drawn in the window of another context. What it hands on has the size of the whole view, so one on the way to another shows a single pixel")]
    private Fin<PlayedFrame> Frame(Picture input, EffectContext context, EffectContext drawn) {
        ColorEncoding light = ColorEncoding.LinearSrgb;
        (NodaTime.Duration time, NodaTime.Duration held, _) = Clock.At(context);
        return from drives in Drives.Traverse(Playing).As()
               from wall in Wall.Traverse(Opened).As()
               from tile in Tile.Traverse(Opened).As()
               from least in PixelExtent.Validated(1, 1)
               from later in Following(context, light)
               select new PlayedFrame(this with { Display = Display.Map(display => Fitted ? Shaped(display) : display) }, input.Converted(context.Encoding, light)) {
                   Time = time, Held = held, Runs = Clock.Pace is not 0f && context.Time.IsSome,
                   Later = later, Drives = drives, Wall = wall, Tile = tile, Window = drawn.Window || Some((drawn.Canvas, Point.Empty)), Passing = Some(least),
               };

        Display Shaped(Display display)
            => display with { Screen = display.Screen with { Face = display.Screen.Face with { SizeWidth = display.Screen.Face.SizeHeight * drawn.Canvas.Width / drawn.Canvas.Height } } };

        Fin<Picture> Opened(string path) => context.Image(path).Map(file => Picture.Of(file, light));

        Fin<Picture> Playing(Clip clip)
            => context.Clip(clip).Map(held => clip.At(context, held).Map(static shown => shown.Index).Match(
                Some: index => held.Covering(index, context.Extent).Converted(ColorEncoding.Linear(context.Working), light),
                None: () => new Picture.Point(held.Covering(0, context.Extent), new ColorTransform.Affine(Matrix4x4.CreateScale(0f)))));
    }

    [Description("Picture every field of an interlaced frame but the first shows, where the shot has moved on by then. The last frame of a shot shows all its fields")]
    private Fin<Option<Picture>> Following(EffectContext context, ColorEncoding light)
        => (from raster in Interlaced
            from now in context.Time
            let then = context.Numbered(now + raster.Line * ((double)raster.Lines / raster.Active.Fields / (Clock.Pace is 0f ? 1d : double.Abs(Clock.Pace))))
            where then != context.Number
            select then).Traverse(then => context.Neighbor(then)).As().Map(found => found.Flatten().Map(next => next.Input.Converted(next.Context.Encoding, light)));
}

[Description("A picture on its way through a video, in linear Rec.709, with what plays beside it. Phosphor, slow cells, the locks of the set and links that feed on the display go on from the one before")]
public sealed record PlayedFrame(PlayedVideo Settings, Picture Picture) : StreamFrame(Picture) {
    [Description("Time since the clip began and the display was switched on, as noise and faults see it")]
    public NodaTime.Duration Held { get; init; }

    [Description("Time from there to the moment a camera films it, which moves the bar its shutter leaves on a tube")]
    public NodaTime.Duration Since { get; init; }

    [Description("Time a frame of the signal stands, where a video is watched as it comes. A drawing takes the frames that went by since the one before, each with the picture in hand, and shows the last again where none did")]
    public Option<NodaTime.Duration> Period { get; init; }

    [Description("Picture a field later, which every field but the first shows")]
    public Option<Picture> Later { get; init; }

    [Description("The whole view, and the first pixel of the part that is drawn. None draws all of it")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }

    public Seq<Picture> Drives { get; init; }

    public Option<Picture> Wall { get; init; }

    public Option<Picture> Tile { get; init; }
}
