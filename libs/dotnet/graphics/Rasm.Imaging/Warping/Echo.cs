using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record Echo : IEffect<Echo> {
    public bool Idle => Count is 1 || Decay is 0f;

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Idle ? Fin.Succ(Option<EffectResult>.None) : context.Playback.Filter(_ => Delay > 0).Match(
            Some: shot => Streamed(input, context, shot.Rate),
            None: () => Layered(input, context))
            .Map(frame => Some<EffectResult>(context.Encoded(context.Generated(frame))));

    private Fin<EchoFrame> Layered(Picture input, EffectContext context) {
        Picture now = context.Decoded(input);
        NodaTime.Duration time = context.Time.IfNone(NodaTime.Duration.Zero);
        return toSeq(Range(1, Delay > 0 ? 0 : Count - 1)).Traverse(Copy).As().Map(copies => new EchoFrame(this, now, context.Working) {
            Copies = copies.Strict(), Runs = Delay > 0, Time = time, Number = Delay > 0 ? int.Max(0, PictureSequence.At(time, Clip.PicturesPerSecond)) : context.Number,
        });

        Fin<Picture> Copy(int index)
            => context.Playback.Match(
                Some: shot => context.Ahead(int.Max(0, context.Number - int.CreateSaturating(double.Round(index * Spacing.TotalSeconds * shot.Rate, MidpointRounding.AwayFromZero))), None)
                    .Map(static held => held.Context.Decoded(held.Input)),
                None: () => Fin.Succ(now));
    }

    private Fin<EchoFrame> Streamed(Picture input, EffectContext context, double rate) {
        NodaTime.Duration Moment(int number) => NodaTime.Duration.FromSeconds(number / rate);
        return StreamFrame.Keys(context, [], context.Number + 1, Moment).Bind(keys => {
            Fin<EchoFrame> Frame(int number, Echo settings, Picture picture, EffectContext known) => settings.Delay is 0 ? settings.Layered(picture, known) : Fin.Succ(new EchoFrame(settings, known.Decoded(picture), known.Working) {
                Number = number, Key = keys[number], Time = Moment(number), Interval = Some(Moment(1)),
                Earlier = earlier => context.Ahead(earlier, None).Bind(held => Frame(earlier, (Echo)held.State, held.Input, held.Context)).Map(static StreamFrame (held) => held),
            });
            return Frame(context.Number, this, input, context);
        });
    }
}

[Description("Earlier pictures in order from the most recent, or a delay that reads the stream of results")]
public sealed record EchoFrame(Echo Settings, Picture Picture, Gamut Working) : StreamFrame(Picture) {
    public Seq<Picture> Copies { get; init; }
}
