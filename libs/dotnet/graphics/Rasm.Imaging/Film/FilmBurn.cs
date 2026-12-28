using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record FilmStop {
    [Description("Time the film has stood in the gate at a time of the shot")]
    public NodaTime.Duration Stood(NodaTime.Duration time)
        => NodaTime.Duration.Max(NodaTime.Duration.Zero, Length > NodaTime.Duration.Zero ? NodaTime.Duration.Min(time - Start, Length) : time - Start);
}

public sealed partial record FilmBurn : IEffect<FilmBurn> {
    private static readonly PixelExtent s_small = PixelExtent.Validated(256, 256).ThrowIfFail();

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

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Filter(_ => Behind.IsNone).Bind(reads => Film(context).Bind(film => reads(film)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Stop.Stood(Seen(context)) == NodaTime.Duration.Zero
            ? Option<EffectResult>.None
            : from scene in context.Time.Map(time => context.At(time - Stop.Stood(time))).IfNone((input, context))
              from film in Film(context)
              from burned in Laid(new Picture.Filtered(scene.Context.Decoded(scene.Input), film), context)
              select Some<EffectResult>(context.Encoded(burned.Opaque));

    private NodaTime.Duration Seen(EffectContext context) => context.Time.IfNone(Stop.Start + Still);

    private Fin<ImageFilter.Burned> Film(EffectContext context)
        => from run in FilmRun.Of(context, Seen(context), context.Seeded(Seed), [], None)
           from heat in Heat(context, context.Numbered(run.Time - Stop.Stood(run.Time)), run, small => new ImageFilter.Burned(this, small) { Wanted = imaging_film_burn_role.heat })
           select new ImageFilter.Burned(this, run) { Held = [.. heat.ToSeq().Map(static held => (imaging_film_burn_role.heat, held))] };

    [Description("Heat a film gives of a small picture of the frame that stands in the gate, so every size and every part of that frame burns alike. None where a still, or a shot without frames, shows no more than the part in hand")]
    internal static Fin<Option<Picture>> Heat(EffectContext context, int standing, FilmRun run, Func<FilmRun, ImageFilter> film) {
        PixelExtent size = context.Canvas.Fitted(s_small);
        return context.Shot.Filter(_ => context.Time.IsSome).Traverse(_ => context.Ahead(standing, Some(size))).As()
            .Map(found => found.Filter(static held => held.Context.Window.IsNone).Map(Picture (held) => new Picture.Filtered(
                held.Context.Extent == size ? held.Context.Decoded(held.Input) : new Picture.Filtered(held.Context.Decoded(held.Input), new ImageFilter.Scale(size, Sampling.Linear)),
                film(new FilmRun(size, run.Time) { Reel = run.Reel }))));
    }

    [Description("Light that passed the film, with what shows through the hole laid under it")]
    internal Fin<Picture> Laid(Picture passed, EffectContext context)
        => Behind.Traverse(clip => context.Clip(clip).Map(held => clip.At(context, held).Map(shown => held.Covering(shown.Index, context.Extent)))).As().Map(behind => behind.Flatten().Match(
            Some: shown => BlendingMode.Normal.Composite(new Picture.Point(shown.Opaque, new ColorTransform.Affine(Matrix4x4.CreateTranslation(-Vector3.One))), passed, 1f, []),
            None: () => passed));
}
