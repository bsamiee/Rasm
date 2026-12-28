using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public EffectNeeds Needs => new() { Time = true, Shot = true, Clips = Behind.Map(static clip => clip.Path).ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        NodaTime.Duration now = context.Time.IfNone(Stop.Start + Still);
        NodaTime.Duration stood = Stop.Length > NodaTime.Duration.Zero ? NodaTime.Duration.Min(now - Stop.Start, Stop.Length) : now - Stop.Start;
        return stood <= NodaTime.Duration.Zero
            ? Option<EffectResult>.None
            : from scene in context.Time.IsSome ? context.At(now - stood) : (Input: input, Context: context)
              from behind in Behind.Traverse(clip => context.Clip(clip).Map(held => clip.At(context, held).Map(shown => held.Covering(shown.Index, context.Extent)))).As()
              let burned = new Picture.Filtered(scene.Context.Decoded(scene.Input), new ImageFilter.Burned(this, now, context.Seeded(Seed)))
              select Some<EffectResult>(context.Encoded(behind.Flatten().Match<Picture>(
                  Some: shown => BlendingMode.Normal.Composite(new Picture.Point(shown.Opaque, new ColorTransform.Affine(Matrix4x4.CreateTranslation(-Vector3.One))), burned, 1f, []),
                  None: () => burned.Opaque)));
    }
}
