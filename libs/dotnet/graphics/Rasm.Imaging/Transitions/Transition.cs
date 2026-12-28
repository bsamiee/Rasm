using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Transitions;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pictures a transition reads beside the two it joins")]
public enum TransitionGuide { Motion, Depths, Order }

[Description("One convex part of a broken pane. Parts with the same body move together. Positions are in meters from the frame center, outline and middle relative to the pivot")]
public sealed record ShardPart(
    uint Body, Seq<Vector2> Outline, Vector2 Pivot, Vector2 Middle, UnitsNet.Length Radius, UnitsNet.Length Size,
    [property: Description("Bit for each edge on a crack, starting with the edge from the first corner to the second")] uint Cracked,
    [property: Description("Whether this part takes strikes for the body, even where its pivot lies outside")] bool BearsPivot,
    NodaTime.Duration Release, UnitsNet.Acceleration Fall, Vector3 Position, Quaternion Turn,
    [property: Description("Meters per second")] Vector3 Velocity, [property: Description("Radians per second")] Vector3 Spin);

public sealed partial record Transition {
    [Description("What it cannot do without as it is set, for a host to offer what it has the pictures for")]
    public Seq<TransitionGuide> Needs
        => Seq<(TransitionGuide Guide, bool Needed)>(
                (TransitionGuide.Motion, Scene.Flow.Carried is not 0f),
                (TransitionGuide.Depths, Scene.Camera.ParallaxX != UnitsNet.Length.Zero || Scene.Camera.ParallaxY != UnitsNet.Length.Zero),
                (TransitionGuide.Order, Geometry.Exists(static sheet => sheet is TransitionContainer { Drawn: true }) || (Scene.Wipe is { Influence: > 0f, Light: var light } && light.X.Equals(light.Y))))
            .Filter(static row => row.Needed).Map(static row => row.Guide).Strict();

    [Description("What it needs and this moment does not bring")]
    public Seq<TransitionGuide> Missing(TransitionMoment moment) => Needs.Filter(guide => !moment.Holds(guide)).Strict();
}

[Description("One moment between two pictures, with what the transition reads beside them")]
public sealed record TransitionMoment([property: Description("Share of the transition done, eased by the host. 0 is the first picture and 1 the second")][property: Range(0d, 1d)] float Progress) {
    [Description("Number of the shown frame, so noise moves between frames")]
    public uint Frame { get; init; }

    [Description("Change of progress in a second, which motion blur follows. Even over the length of the transition where none is stated, and 0 at rest")]
    public Option<float> Rate { get; init; }

    [Description("Way each place of the first picture takes into the second. The whole transition is one second of its clip")]
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }

    [Description("The same from the second picture back to the first, where it has one of its own")]
    public Option<(Picture Vectors, shading_motion_field Field)> Returning { get; init; }

    [Description("Depths of the two pictures in red, from 0 at the nearest point to 1")]
    public Option<(Picture First, Picture Second)> Depths { get; init; }

    [Description("Moment in red, or for a ranked outline its distance along as a share, piece number, start and end in RGBA. Drawn containers read signed distances in red and green")]
    public Option<Picture> Order { get; init; }

    [Description("Share of its sites a crazed pane keeps at each place, in red, so its shards are small where it is 1 and large near 0")]
    public Option<Picture> Density { get; init; }

    [Description("Body numbers in red, 1 through 1024 and zero for empty. Up to 1024 rectangular parts in reading order replace sites and radial cracks")]
    public Option<Picture> Labels { get; init; }

    [Description("Light through the film of the first picture, with remaining film in alpha. On a flat sheet the second picture replaces bare lamp light")]
    public Option<Picture> Transmitted { get; init; }

    [Description("Light of the first picture played on tape with missing lines left open for the second picture on a flat sheet")]
    public Option<Picture> Played { get; init; }

    public TransitionMoment ThroughFilm(Picture first, FilmBurnFilter burning, Option<FilmWearFilter> wear = default)
        => this with {
            Transmitted = new Picture.Filtered(wear.Map<Picture>(marks => new Picture.Filtered(first, marks)).IfNone(first), burning with { Heats = false }),
            Played = None,
        };

    public TransitionMoment ThroughTape(Picture first, PixelExtent extent, VideoPath path, NodaTime.Duration seconds, Option<DamagedSignal> glitch = default) {
        Picture signal = glitch.Map(damage => new Picture.Generated(extent, damage with {
            Codes = first.Converted(ColorEncoding.LinearSrgb, ColorEncoding.Srgb),
            Moves = false,
        }).Converted(ColorEncoding.Srgb, ColorEncoding.LinearSrgb)).IfNone(first);
        PlayedVideo video = new() { Path = path with { Receiver = path.Receiver with { OpenLines = true } } };
        return this with { Transmitted = None, Played = new Picture.Generated(extent, new PlayedFrame(video, signal) { Held = seconds, Time = seconds }) };
    }

    public static implicit operator TransitionMoment(float progress) => new(progress);

    internal bool Holds(TransitionGuide guide)
        => guide switch { TransitionGuide.Motion => Motion.IsSome, TransitionGuide.Depths => Depths.IsSome, TransitionGuide.Order => Order.IsSome };
}
