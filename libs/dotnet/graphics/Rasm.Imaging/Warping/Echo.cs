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
            Some: shot => StreamFrame.Streamed(this, input, context, shot.Rate, static (settings, picture, known) =>
                settings.Delay is 0 ? settings.Layered(picture, known) : new EchoFrame(settings, known.Decoded(picture), known.Working)),
            None: () => Layered(input, context))
            .Map(frame => Some<EffectResult>(context.Encoded(context.Generated(frame))));

    private Fin<StreamFrame> Layered(Picture input, EffectContext context) {
        Picture now = context.Decoded(input);
        NodaTime.Duration time = context.Time.IfNone(NodaTime.Duration.Zero);
        return toSeq(Range(1, Delay > 0 ? 0 : Count - 1)).Traverse(Copy).As().Map(StreamFrame (copies) => new EchoFrame(this, now, context.Working) {
            Copies = copies.Strict(), Runs = Delay > 0, Time = time, Number = Delay > 0 ? int.Max(0, PictureSequence.At(time, Clip.PicturesPerSecond)) : context.Number,
        });

        Fin<Picture> Copy(int index)
            => context.Playback.Match(
                Some: shot => context.Ahead(int.Max(0, context.Number - int.CreateSaturating(double.Round(index * Spacing.TotalSeconds * shot.Rate, MidpointRounding.AwayFromZero))), None)
                    .Map(static held => held.Context.Decoded(held.Input)),
                None: () => Fin.Succ(now));
    }
}

[Description("Earlier pictures in order from the most recent, or a delay that reads the stream of results")]
public sealed record EchoFrame(Echo Settings, Picture Picture, Gamut Working) : StreamFrame(Picture) {
    public Seq<Picture> Copies { get; init; }
}
