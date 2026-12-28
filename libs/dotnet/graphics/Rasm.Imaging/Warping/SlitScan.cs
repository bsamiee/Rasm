using System.ComponentModel;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record SlitScan : IEffect<SlitScan> {
    public bool Idle => Speed is 0f || ((float)Band is 0f && Opening is 0f);

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Shot.Filter(shot => !shot.Unstated && context.Time.IsSome && context.Number >= 0).Match(
            Some: shot => Streamed(input, context, shot.Rate),
            None: () => Fin.Succ(new SlitFrame(this, context.Decoded(input)) { Time = context.Time.IfNone(NodaTime.Duration.Zero) }))
            .Map(frame => Some<EffectResult>(context.Encoded(context.Generated(frame))));

    private Fin<SlitFrame> Streamed(Picture input, EffectContext context, double rate) {
        return StreamFrame.Keys(context, [], context.Number + 1, Moment).Map(keys => {
            return Frame(context.Number, this, input, context);

            SlitFrame Frame(int number, SlitScan settings, Picture picture, EffectContext known) => new(settings, known.Decoded(picture)) {
                Number = number,
                Key = keys[number],
                Time = Moment(number),
                Interval = Some(Moment(1)),
                Earlier = earlier => context.Ahead(earlier, None).Map(StreamFrame (held) => Frame(earlier, (SlitScan)held.State, held.Input, held.Context)),
            };
        });

        NodaTime.Duration Moment(int number) => NodaTime.Duration.FromSeconds(number / rate);
    }
}

[Description("A slit across this picture adds a strip to those of the frames before it")]
public sealed record SlitFrame(SlitScan Settings, Picture Picture) : StreamFrame(Picture);
