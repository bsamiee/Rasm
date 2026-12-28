using System.ComponentModel;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record SlitScan : IEffect<SlitScan> {
    public bool Idle => Speed is 0f || ((float)Band is 0f && Opening is 0f);

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Playback.Match(
            Some: shot => StreamFrame.Streamed(this, input, context, shot.Rate, static (settings, picture, known) => new SlitFrame(settings, known.Decoded(picture))),
            None: () => Fin.Succ<StreamFrame>(new SlitFrame(this, context.Decoded(input)) { Time = context.Time.IfNone(NodaTime.Duration.Zero) }))
            .Map(frame => Some<EffectResult>(context.Encoded(context.Generated(frame))));
}

[Description("A slit across this picture adds a strip to those of the frames before it")]
public sealed record SlitFrame(SlitScan Settings, Picture Picture) : StreamFrame(Picture);
