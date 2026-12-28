using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record FilmStock : IDomains<FilmStock> {
    public static Seq<DomainRule<FilmStock>> Domains { get; } = [
        DomainRule.Of(static (FilmStock state) => state.Grain, static state => FilmGranularity.Presets.Offered(state.Grain)),
        DomainRule.Of(static (FilmStock state) => state.Halation, static state => FilmHalation.Presets.Offered(state.Halation)),
    ];

    public override string ToString() => Presets.Titled(this);
}

public sealed partial record FilmGranularity {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record FilmHalation {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record FilmStage : IDomains<FilmStage> {
    public static Seq<DomainRule<FilmStage>> Domains { get; } = [DomainRule.Of(static (FilmStage state) => state.Stock, static state => FilmStock.Presets.Offered(state.Stock))];

    [Description("The stock exposed as metered and developed as published")]
    public static implicit operator FilmStage(FilmStock stock) => new() { Stock = stock };

    public override string ToString() => Stock.Layers.IsEmpty ? "None" : $"{Stock}";
}

public sealed partial record FilmProcess : IDomains<FilmProcess> {
    private static readonly PixelExtent s_table = PixelExtent.Validated(FilmTypes.film_table_width, FilmTypes.film_table_height).ThrowIfFail();

    public static Seq<DomainRule<FilmProcess>> Domains { get; } = [
        DomainRule.Of(static (FilmProcess state) => state.Print, static state => new FilmStage().Cons(FilmStock.Presets.Map(static preset => (FilmStage)preset.Value)).Add(state.Print).Distinct()),
    ];

    public override string ToString() => Presets.Find(preset => preset.Value.Equals(this)).Map(static preset => preset.Title).IfNone(() => $"{Camera}");

    public Fin<ViewTransform> Developed()
        => Table(Gamut.StandardRgb).Map(static table => new ViewTransform(ColorEncoding.LinearSrgb, [new ColorTransform.Film(table)], ColorEncoding.LinearSrgb));

    public Fin<FilmProcess> Admitted()
        => Domain.Admitted(this).Bind(static process => Fault.Unless(!process.Camera.Stock.Layers.IsEmpty, ImagingReason.Range, nameof(Camera)).Map(_ => process));

    [Description("Response, curves and dyes of the process, for ColorTransform.Film and FilmProcess.Exposed")]
    public Fin<Picture> Table(Gamut working)
        => Admitted().Map<Picture>(process => new Picture.Generated(s_table, new ProceduralField.FilmTable(process, working)));
}

[Description("The scene photographed on film, printed and shown")]
public sealed record FilmPhotograph(FilmProcess Process) : IEffect<FilmPhotograph>, IDomains<FilmPhotograph> {
    public static Seq<DomainRule<FilmPhotograph>> Domains { get; } = [
        DomainRule.Of(static (FilmPhotograph state) => state.Gauge, static state => FilmGauge.Presets.Offered(state.Gauge)),
        DomainRule.Of(static (FilmPhotograph state) => state.PrintGauge, static state => FilmGauge.Presets.Offered(state.PrintGauge.ToSeq())),
    ];

    public static FilmPhotograph Default { get; } = new(FilmProcess.Default);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten) { Gauge = FilmGauge.Super16, Print = FilmWear.Vintage };
    public static FilmPhotograph RetroGrainy { get; } = new(FilmProcess.Tungsten with {
        Camera = FilmProcess.Tungsten.Camera with { Stops = -2f, Development = new() { Push = 2f } },
    }) { Gauge = FilmGauge.Super8 };
    public static FilmPhotograph Damaged { get; } = Default with { Camera = FilmWear.Dusty, Print = FilmWear.Damaged };
    public static FilmPhotograph Burning { get; } = AuthenticVintage with { Gauge = FilmGauge.Super8, Burn = FilmBurn.Default };

    [Description("Film in the camera")] public FilmGauge Gauge { get; init; } = FilmGauge.Super35;
    [Description("Film the print is made on. Omit for that of the camera, enlarged with the print")] public Option<FilmGauge> PrintGauge { get; init; }

    [Description("Grain of the fast, medium and slow crystals of the camera film against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan")]
    public Vector3 CameraGrain { get; init; } = Vector3.One;
    [Description("Grain of the fast, medium and slow crystals of the print")] public Vector3 PrintGrain { get; init; } = Vector3.One;

    [Description("What the camera film and the gate of the camera went through. Both stay on the picture through every later stage, and dust on a negative prints white")]
    public FilmWear Camera { get; init; } = new();
    [Description("What the print and the gate of the projector or scanner went through. Film shown without a print passes that gate as well")] public FilmWear Print { get; init; } = new();

    [Description("Light that reached the camera film past the lens")] public Seq<LightLeak> Leaks { get; init; }
    [Description("Deviation of the exposure from frame to frame in stops")][Range(0d, 1d)] public float Flicker { get; init; }

    [Description("Stops by which the first frame of the shot is over the others, as the camera comes up to speed. Each frame after it is over by a quarter of the one before")]
    [Range(-4d, 4d), Usual(0d, 1d)] public float Starting { get; init; }

    [Description("Film that sticks in the projector and stands there. A burn states a stop of its own")] public Option<FilmStop> Stop { get; init; }
    [Description("Film that sticks in the projector and burns. Its gauge and strip are those of the photograph")] public Option<FilmBurn> Burn { get; init; }

    [Description("Share of the film's own color and tone, 0 keeps the picture's color and takes the texture of the film alone")][Range(0d, 1d)] public float Color { get; init; } = 1f;

    [Description("Pictures that marks of the shape Picture take, as light that passes. A mark names one by its place, counted from 1")] public Seq<string> Drawings { get; init; }
    [Description("Where scattered marks fall. A mask keeps a face clean of them")] public Coverage Marked { get; init; } = Coverage.Whole;

    [Description("Number the first frame of the shot has on the strip")] public int First { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public int Seed { get; init; }

    [Description("How the film sticks, as its burn says where it has one")]
    public Option<FilmStop> Sticks => Burn.Map(static burn => burn.Stop) || Stop;

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Clock.Needs + new EffectNeeds { Images = Drawings, Time = Sticks.IsSome, Shot = Sticks.IsSome || Gauge.Runs };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Filter(_ => Marked.Layers.IsEmpty && Burns(Seen(context)).Bind(static burn => burn.Behind).IsNone).Bind(reads =>
            (from scene in Gauge.Scene(new Picture.Frame(), context, Clock, Sticks)
             from film in Film(context, scene.Context.Number, [], None)
             from reach in reads(film)
             select reach).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from process in Process.Admitted()
           from scene in Gauge.Scene(input, context, Clock, Sticks)
           from guide in Marked.Plane(scene.Input, scene.Context)
           from film in Film(context, scene.Context.Number, Drawings, guide)
           let light = scene.Context.Decoded(scene.Input)
           from passed in Burns(film.Run.Time).Filter(static burn => burn.Behind.IsSome)
               .Traverse(burn => burn.Laid(new Picture.Filtered(light, film with { Wanted = film_role.transmitted }), context)).As()
           select Some<EffectResult>(context.Encoded(new Picture.Filtered(light, film with { Held = [.. film.Held, .. passed.ToSeq().Map(static held => (film_role.transmitted, held))] })));

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };

    private Option<FilmBurn> Burns(NodaTime.Duration time) => Burn.Filter(burn => burn.Stop.Stood(time) > NodaTime.Duration.Zero);

    private Fin<ImageFilter.Photographed> Film(EffectContext context, int standing, Seq<string> drawings, Option<Picture> guide)
        => from run in FilmRun.Of(context, Seen(context), context.Seeded(Seed), drawings, guide)
           from heat in Burns(run.Time).Traverse(_ => FilmBurn.Heat(context, standing, run, small => new ImageFilter.Photographed(this, small, context.Working) { Wanted = film_role.heat })).As()
           select new ImageFilter.Photographed(this, run, context.Working) { Held = [.. heat.Flatten().ToSeq().Map(static held => (film_role.heat, held))] };

    [Description("Time of the film that shows. A still of film that burns shows it burning")]
    private NodaTime.Duration Seen(EffectContext context) => Burn.Filter(_ => context.Time.IsNone).Map(static burn => burn.Stop.Start + burn.Still).IfNone(() => Clock.At(context).Held);
}
