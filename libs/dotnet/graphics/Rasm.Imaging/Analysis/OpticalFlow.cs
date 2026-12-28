using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record OpticalFlow(Picture Picture, Picture Target, FlowSettings Settings) : PictureGenerator;

public sealed record CameraVelocity(Picture Depth, Camera Current, Camera Previous) : PictureGenerator;

public sealed record MotionLayer(Picture Vectors, shading_motion_field Field) {
    public UnitRect Place { get; init; } = UnitRect.Unit;

    public float Share { get; init; } = 1f;

    public bool Added { get; init; }
}

public sealed record JoinedMotion(Seq<MotionLayer> Layers, float Seconds) : PictureGenerator;

public sealed record PictureBetween(Picture Picture, Picture Next, FlowSettings Settings, float Moment) : PictureGenerator {
    public float Interval { get; init; } = 1f;

    public Option<(Picture Vectors, shading_motion_field Field)> Forward { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field)> Backward { get; init; }
}

public sealed record Retiming : IEffect<Retiming> {
    public static Retiming Default { get; } = new();
    public static Retiming Fast { get; } = new() { Speed = 2f };

    [Usual(-2d, 2d)] public float Speed { get; init; } = 0.5f;
    public NodaTime.Duration Start { get; init; }
    public FlowSettings Flow { get; init; } = FlowSettings.Default;

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Shot.Filter(shot => !shot.Unstated && context.Time.IsSome).Match(
            Some: shot => Played(shot, context), None: static () => Option<EffectResult>.None);

    private Fin<Option<EffectResult>> Played(Shot shot, EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.Max(Start + context.Time.IfNone(NodaTime.Duration.Zero) * Speed, NodaTime.Duration.Zero);
        int first = context.Numbered(time);
        int last = shot.Frames.IfNone(int.MaxValue) - 1;
        float moment = first >= last ? 0f : (float)(time.TotalSeconds * shot.Rate - first);
        return from source in context.At(first > last ? NodaTime.Duration.FromSeconds(last / shot.Rate) : time)
               let light = source.Input.Converted(source.Context.Encoding, context.Encoding)
               from next in moment > 0f ? context.Neighbor(first + 1) : Option<(IEffect State, Picture Input, EffectContext Context)>.None
               select Some<EffectResult>(next.Fold(light, (picture, other) => context.Generated(new PictureBetween(
                   picture, other.Input.Converted(other.Context.Encoding, context.Encoding), Flow, moment) { Interval = (float)(1d / shot.Rate) })));
    }
}
