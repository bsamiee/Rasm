using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
public sealed record OpticalFlow(Picture Picture, Picture Target, FlowSettings Settings) : PictureGenerator;

[Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
public sealed record CameraVelocity(Picture Depth, Camera Current, Camera Previous) : PictureGenerator;

[Description("Motion of a part of a frame, as a clip, a fluid or a drawn stroke gives it, and how its vectors read")]
public sealed record MotionLayer(Picture Vectors, shading_motion_field Field) {
    [Description("Place of its picture on the frame. Nothing outside moves")]
    public UnitRect Place { get; init; } = UnitRect.Unit;

    [Description("Share of its motion taken, below 0 to run against it")]
    public float Share { get; init; } = 1f;

    [Description("Whether it moves on top of the motion below, as smoke drifts through a picture that pans. Else it takes its place as far as it is trusted")]
    public bool Added { get; init; }
}

[Description("One motion of a whole frame made of several, the lowest first, in pixels with trust from 0 to 1 over the seconds stated, below 0 to lead back")]
public sealed record JoinedMotion(Seq<MotionLayer> Layers, float Seconds) : PictureGenerator;

[Description("Picture between two others, its moment the share of the way to the second")]
public sealed record PictureBetween(Picture Picture, Picture Next, FlowSettings Settings, float Moment) : PictureGenerator {
    [Description("Seconds from the first picture to the second")]
    public float Interval { get; init; } = 1f;

    [Description("Motion of the first picture, as a renderer, a fluid or a drawn stroke gives it, its moment counted from that picture. Held alone it moves both, and without either the settings find it")]
    public Option<(Picture Vectors, shading_motion_field Field)> Forward { get; init; }

    [Description("Motion of the second picture, its moment counted from that picture")]
    public Option<(Picture Vectors, shading_motion_field Field)> Backward { get; init; }
}

[Description("Plays the shot from a chosen time at a different speed, following motion between the captured frames")]
public sealed record Retiming : IEffect<Retiming> {
    public static Retiming Default { get; } = new();
    public static Retiming Fast { get; } = new() { Speed = 2f };

    [Description("Seconds of the shot played in a second. Negative runs backward, zero holds the starting picture")]
    [Usual(-2d, 2d)] public float Speed { get; init; } = 0.5f;
    public NodaTime.Duration Start { get; init; }
    public FlowSettings Flow { get; init; } = FlowSettings.Default;

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Shot.Filter(shot => !shot.Unstated && context.Time.IsSome).Match(
            Some: shot => Played(shot, context), None: static () => Fin.Succ(Option<EffectResult>.None));

    private Fin<Option<EffectResult>> Played(Shot shot, EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.Max(Start + context.Time.IfNone(NodaTime.Duration.Zero) * Speed, NodaTime.Duration.Zero);
        int first = context.Numbered(time);
        int last = shot.Frames.IfNone(int.MaxValue) - 1;
        float moment = first >= last ? 0f : (float)(time.TotalSeconds * shot.Rate - first);
        return from source in context.At(first > last ? NodaTime.Duration.FromSeconds(last / shot.Rate) : time)
               let light = source.Input.Converted(source.Context.Encoding, context.Encoding)
               from next in moment > 0f ? context.Neighbor(first + 1) : Fin.Succ(Option<(IEffect State, Picture Input, EffectContext Context)>.None)
               select Some<EffectResult>(next.Fold(light, (picture, other) => context.Generated(new PictureBetween(
                   picture, other.Input.Converted(other.Context.Encoding, context.Encoding), Flow, moment) { Interval = (float)(1d / shot.Rate) })));
    }
}
