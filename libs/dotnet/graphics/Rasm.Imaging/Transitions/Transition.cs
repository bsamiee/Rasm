using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Transitions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TransitionGuide { Motion, Depths, Order }

public sealed record ShardPart(
    uint Body, Seq<Vector2> Outline, Vector2 Pivot, Vector2 Middle, UnitsNet.Length Radius, UnitsNet.Length Size,
    uint Cracked,
    bool BearsPivot,
    NodaTime.Duration Release, UnitsNet.Acceleration Fall, Vector3 Position, Quaternion Turn,
    Vector3 Velocity, Vector3 Spin);

public sealed partial record Transition {
    public Seq<TransitionGuide> Needs
        => Seq<(TransitionGuide Guide, bool Needed)>(
                (TransitionGuide.Motion, Scene.Flow.Carried is not 0f),
                (TransitionGuide.Depths, Scene.Camera.ParallaxX != UnitsNet.Length.Zero || Scene.Camera.ParallaxY != UnitsNet.Length.Zero),
                (TransitionGuide.Order, Geometry.Exists(static sheet => sheet is TransitionContainer { Drawn: true }) || (Scene.Wipe is { Influence: > 0f, Light: var light } && light.X.Equals(light.Y))))
            .Filter(static row => row.Needed).Map(static row => row.Guide).Strict();

    public Seq<TransitionGuide> Missing(TransitionMoment moment) => Needs.Filter(guide => !moment.Holds(guide)).Strict();
}

public sealed record TransitionMoment([property: Range(0d, 1d)] float Progress) {
    public uint Frame { get; init; }

    public Option<float> Rate { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field)> Returning { get; init; }

    public Option<(Picture First, Picture Second)> Depths { get; init; }

    public Option<Picture> Order { get; init; }

    public Option<Picture> Density { get; init; }

    public Option<Picture> Labels { get; init; }

    public Option<Picture> Transmitted { get; init; }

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
