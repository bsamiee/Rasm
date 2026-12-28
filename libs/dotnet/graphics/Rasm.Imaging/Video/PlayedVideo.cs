using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
using UnitsNet.Units;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PATHS]

public sealed partial record VideoPath : IDomains<VideoPath> {
    public static Seq<DomainRule<VideoPath>> Domains { get; } = [
        DomainRule.Of(static (VideoPath state) => state.Standard, static state => VideoStandard.Presets.Offered(state.Standard)),
        DomainRule.Of(static (VideoPath state) => state.Camera, static state => VideoCamera.Presets.Offered(state.Camera, Default.Camera)),
        DomainRule.Of(static (VideoPath state) => state.Receiver, static state => VideoReceiver.Presets.Offered(state.Receiver)),
    ];

    public override string ToString() => Presets.Titled(this);
}

public sealed partial record VideoLink : IDomains<VideoLink> {
    public static Seq<DomainRule<VideoLink>> Domains { get; } = [
        DomainRule.Of(static (VideoLink state) => state.Patch, static state => VideoPatch.Presets.Offered(state.Patch, Default.Patch)),
        DomainRule.Of(static (VideoLink state) => state.Channel, static state => VideoChannel.Presets.Offered(state.Channel, Default.Channel)),
        DomainRule.Of(static (VideoLink state) => state.Tape, static state => VideoTape.Presets.Offered(state.Tape, Default.Tape)),
    ];
}

public sealed partial record VideoStandard {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record VideoCamera {
    public override string ToString() => Presets.Titled(this, VideoPath.Default.Camera);
}

public sealed partial record VideoPatch {
    public override string ToString() => Presets.Titled(this, VideoLink.Default.Patch);
}

public sealed partial record VideoChannel {
    public override string ToString() => Presets.Titled(this, VideoLink.Default.Channel);
}

public sealed partial record VideoTape {
    public override string ToString() => Presets.Titled(this, VideoLink.Default.Tape);
}

public sealed partial record VideoReceiver {
    public override string ToString() => Presets.Titled(this);
}

// --- [DISPLAYS]

public sealed partial record Display : IDomains<Display> {
    public static Seq<DomainRule<Display>> Domains { get; } = [
        DomainRule.Of(static (Display state) => state.Phosphor, static state => DisplayPhosphor.Presets.Offered(state.Phosphor)),
        DomainRule.Of(static (Display state) => state.Screen.Layout, static state => DisplayLayout.Presets.Offered(state.Screen.Layout)),
        DomainRule.Of(static (Display state) => state.Screen.Face.Glass, static state => DisplayGlass.Presets.Offered(state.Screen.Face.Glass)),
    ];

    [Description("This display with a face of another width over its height, as tall as before")]
    public Display Shaped(double aspect) => this with { Screen = Screen with { Face = Screen.Face with { SizeWidth = Screen.Face.SizeHeight * aspect } } };

    public override string ToString() => Presets.Titled(this);
}

public sealed partial record DisplayPhosphor {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record DisplayLayout {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record DisplayGlass {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record DisplayView {
    [Description("View straight on a display, in a room bright enough for one that gives no light")]
    public static DisplayView Of(Display display)
        => (display.Cells.Emission, Gamut.StandardRgb.Linear(display.Cells.Reflector)) switch {
            (0f, var returned) when float.Max(float.Max(returned.X, returned.Y), returned.Z) is > 0f and var brightest => Straight with { Ambient = 1f / brightest },
            _ => Straight,
        };

    public override string ToString() => Presets.Titled(this);
}

// --- [PLAYBACK]

[Description("A picture sent through a camera, wires, tapes and a set, shown on a display and looked at. A tube behind a path draws the lines, fields and rate of the signal")]
public sealed record PlayedVideo : IEffect<PlayedVideo>, IDomains<PlayedVideo> {
    public static Seq<DomainRule<PlayedVideo>> Domains { get; } = [
        DomainRule.Of(static (PlayedVideo state) => state.Path, static state => VideoPath.Presets.Offered(state.Path.ToSeq())),
        DomainRule.Of(static (PlayedVideo state) => state.Display, static state => Video.Display.Presets.Offered(state.Display.ToSeq())),
        DomainRule.Of(static (PlayedVideo state) => state.View, static state => DisplayView.Presets.Offered(state.View.ToSeq() + state.Display.Map(DisplayView.Of).ToSeq())),
        DomainRule.Of(static (PlayedVideo state) => state.Wall, static _ => EffectFiles.Picture),
        DomainRule.Of(static (PlayedVideo state) => state.Tile, static _ => EffectFiles.Picture),
    ];

    public static PlayedVideo Default { get; } = new() { Path = VideoPath.Vhs };

    [Description("Every path without a display, and every display with the picture as it is")]
    public static Seq<Preset<PlayedVideo>> Presets { get; } =
        VideoPath.Presets.Map(static preset => preset.Map(static path => new PlayedVideo { Path = path }))
        + Video.Display.Presets.Map(static preset => preset.Map(static display => new PlayedVideo { Display = display }));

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

    private Option<VideoRaster> Interlaced => Path.Map(static path => path.Standard.Raster).Filter(static raster => raster.Scan is not VideoScanMode.Progressive);

    public EffectNeeds Needs
        => Drives.Fold(new EffectNeeds { Images = Wall.ToSeq() + Tile.ToSeq(), Shot = Interlaced.IsSome }, static (needs, clip) => needs + EffectNeeds.FromSettings(clip))
            + (Path.IsSome || Display.Exists(static display => display.Cells.Dither > 0f) || View.Exists(static view => view.Shutter > NodaTime.Duration.Zero) ? Clock.Needs : EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorEncoding.LinearSrgb;
        return from room in Fault.Unless(Drives.Count <= 4, ImagingReason.Range, Drives.Count)
               from drives in Drives.Traverse(Playing).As()
               from wall in Wall.Traverse(Opened).As()
               from tile in Tile.Traverse(Opened).As()
               let shown = context.Field(new PlayedFrame(
                   Fitted ? this with { Display = Display.Map(display => display.Shaped((double)context.Extent.Width / context.Extent.Height)) } : this, input.Converted(context.Encoding, light)) {
                   Time = Clock.At(context).Held,
                   Interval = Clock.Pace is 0f ? None : context.Time.Bind(_ => context.Shot).Map(shot => NodaTime.Duration.FromSeconds(double.Abs(Clock.Pace) / shot.Rate)),
                   Later = Following(context, light), Drives = drives, Wall = wall, Tile = tile,
               }).Converted(light, context.Encoding)
               select Some<EffectResult>(Display.IsSome ? shown : input.Recolored(shown));

        Fin<Picture> Opened(string path) => context.Image(path).Map(file => Picture.Of(file, light));

        Fin<Picture> Playing(Clip clip)
            => context.Clip(clip).Map(held => clip.At(context, held).Map(static shown => shown.Index).Match(
                Some: index => held.Covering(index, context.Extent).Converted(ColorEncoding.Linear(context.Working), light),
                None: () => new Picture.Point(held.Covering(0, context.Extent), new ColorTransform.Affine(Matrix4x4.CreateScale(0f)))));
    }

    [Description("Picture the second field of an interlaced frame shows, where the shot has moved on by then. The last frame of a shot shows both fields")]
    private Option<Picture> Following(EffectContext context, ColorEncoding light)
        => from raster in Interlaced
           from now in context.Time
           let then = now + raster.Line * (0.5d * raster.Lines)
           where context.Numbered(then) != context.Number
           from next in context.At(then).ToOption()
           select next.Input.Converted(next.Context.Encoding, light);
}

[Description("A picture on its way through a video, in linear Rec.709, with what plays beside it")]
public sealed record PlayedFrame(PlayedVideo Settings, Picture Picture) : ProceduralField {
    [Description("Time since the clip began and the display was switched on")]
    public NodaTime.Duration Time { get; init; }

    [Description("Time since the frame before, which phosphor, slow cells and links that feed on the display go on from. None starts each picture anew")]
    public Option<NodaTime.Duration> Interval { get; init; }

    [Description("Picture a field later, for interlaced scan")]
    public Option<Picture> Later { get; init; }

    public Seq<Picture> Drives { get; init; }

    public Option<Picture> Wall { get; init; }

    public Option<Picture> Tile { get; init; }
}
