using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record FilmStop {
    [Description("Time the film has stood in the gate at a time of the shot")]
    public NodaTime.Duration Stood(NodaTime.Duration time)
        => NodaTime.Duration.Max(NodaTime.Duration.Zero, Length > NodaTime.Duration.Zero ? NodaTime.Duration.Min(time - Start, Length) : time - Start);

    [Description("Picture in the gate at a time of the film, which is the one that stopped there while the film stands")]
    internal Fin<(Picture Input, EffectContext Context)> Scene(Picture input, EffectContext context, NodaTime.Duration time)
        => context.Time.Filter(_ => Stood(time) > NodaTime.Duration.Zero).Map(now => context.At(now - Stood(time))).IfNone((input, context));
}

public sealed partial record FilmBurn : IEffect<FilmBurn> {
    [Description("When the film sticks in the gate, for how long, and how it creeps there")]
    public FilmStop Stop { get; init; } = FilmStop.Default;

    [Description("Film the picture lies on, which sets how wide it is under the lamp")]
    public FilmGauge Gauge { get; init; } = FilmGauge.Super8;

    [Description("What shows through the hole. Omit for the bare light of the lamp")]
    public Option<Clip> Behind { get; init; }

    [Description("Time after the film sticks that a still shows")]
    public NodaTime.Duration Still { get; init; } = NodaTime.Duration.FromSeconds(11);

    [Description("Another number burns with other blisters, streaks and tears")]
    public int Seed { get; init; }

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + new EffectNeeds { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        NodaTime.Duration now = context.Time.IfNone(Stop.Start + Still);
        return Stop.Stood(now) == NodaTime.Duration.Zero
            ? Option<EffectResult>.None
            : from scene in Stop.Scene(input, context, now)
              from burned in Laid(new Picture.Filtered(scene.Context.Decoded(scene.Input), new ImageFilter.Burned(this, now, context.Seeded(Seed))), context)
              select Some<EffectResult>(context.Encoded(burned.Opaque));
    }

    [Description("Light that passed the film, with what shows through the hole laid under it")]
    internal Fin<Picture> Laid(Picture passed, EffectContext context)
        => Behind.Traverse(clip => context.Clip(clip).Map(held => clip.At(context, held).Map(shown => held.Covering(shown.Index, context.Extent)))).As().Map(behind => behind.Flatten().Match(
            Some: shown => BlendingMode.Normal.Composite(new Picture.Point(shown.Opaque, new ColorTransform.Affine(Matrix4x4.CreateTranslation(-Vector3.One))), passed, 1f, []),
            None: () => passed));
}
