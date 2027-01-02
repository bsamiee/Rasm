using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FilmRole {
    Exposed,
    Table,
    Light,
    Negative,
    Print,
    Transmitted,
    Projected,
    Picture,
    Heat,
    Returned,
    PrintReturned,
}

public closed record FilmLight {
    public sealed record Color : FilmLight;
    public sealed record Layers : FilmLight;

    public sealed record Spectrum(
        Picture Slices,
        UnitsNet.Length Shortest,
        UnitsNet.Length Interval,
        bool Radiant = false) : FilmLight;
}

public sealed record FilmDodge(Coverage Where) {
    public static FilmDodge Default { get; } = new(Coverage.Center);

    [Range(-8d, 8d)][Usual(-2d, 2d)] public float Light { get; init; } = -0.5f;

    [Range(-8d, 8d)][Usual(-1d, 1d)] public Vector3 Filter { get; init; }

    [Range(-4d, 4d)][Usual(-1d, 1d)] public float Contrast { get; init; }

    internal Fin<Field> Stops(Picture input, EffectContext context) {
        Field whole = new Vector4(new Vector3(Light) + Filter, Contrast);
        return Where.Plane(input, context).Map(place => place.Map(plane => Field.Of(Some(plane)).X * whole).IfNone(whole));
    }
}

public sealed partial record FilmStage {
    public static implicit operator FilmStage(FilmStock stock) => new() { Stock = stock };

    static Option<string> INamedValues<FilmStage>.Described(FilmStage value) => value.Stock.Layers.IsEmpty ? nameof(None) : StateShape.Of<FilmStock>().Named(value.Stock);
}

public sealed partial record FilmProcess {
    private static readonly PixelExtent s_table = PixelExtent.Validated(FilmTypes.imaging_film_table_width, FilmTypes.imaging_film_table_height).ThrowIfFail();

    public static Seq<DomainRule<FilmProcess>> Domains { get; } = [
        DomainRule.Of(static (FilmProcess state) => state.Print, static state => new FilmStage().Cons(FilmStock.Presets.Map(static preset => (FilmStage)preset.Value)).Add(state.Print).Distinct()),
    ];

    internal Fin<Unit> Loaded => Fault.Unless(!Camera.Stock.Layers.IsEmpty, ImagingReason.Missing, nameof(Camera));

    public Fin<ViewTransform> Developed(Gamut working) {
        ColorEncoding linear = ColorEncoding.Linear(working);
        return Table(working).Map(table => new ViewTransform(linear, [new ColorTransform.Film(table)], linear));
    }

    public Fin<Picture> Table(Gamut working)
        => from admitted in Domain.Admitted(this)
           from loaded in Loaded
           select (Picture)new Picture.Generated(s_table, new FilmTable(this, working));

    static Option<string> INamedValues<FilmProcess>.Described(FilmProcess value)
        => Presets.Exists(preset => preset.Value == value) ? None : StateShape.Of<FilmStage>().Named(value.Camera);
}

public sealed record FilmTable(FilmProcess Process, Gamut Working) : PictureGenerator;

public sealed record FilmFilter(FilmPhotograph Film, FilmRun Run, Gamut Working) : ImageFilter {
    public FilmLight Light { get; init; } = new FilmLight.Color();
    public Option<Picture> Dodging { get; init; }
    public HashMap<FilmRole, Picture> Held { get; init; }
    public FilmRole Wanted { get; init; } = FilmRole.Picture;
    public bool Straight { get; init; }
}

public sealed record FilmPhotograph(FilmProcess Process) : IEffect<FilmPhotograph> {
    public static FilmPhotograph Default { get; } = new(FilmProcess.Default);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten) { Gauge = FilmGauge.Super16, Print = FilmWear.Vintage };

    public static FilmPhotograph RetroGrainy { get; } = new(FilmProcess.Tungsten with {
        Camera = FilmProcess.Tungsten.Camera with { Stops = -2f, Development = new() { Push = 2f } },
    }) { Gauge = FilmGauge.Super8 };

    public static FilmPhotograph Dodged { get; } = new(FilmProcess.SilverPrint) { Gauge = FilmGauge.Still35, Dodging = [FilmDodge.Default, new(Coverage.Edges) { Light = 0.6f }] };
    public static FilmPhotograph Damaged { get; } = Default with { Camera = FilmWear.Dusty, Print = FilmWear.Damaged };
    public static FilmPhotograph Burning { get; } = AuthenticVintage with { Gauge = FilmGauge.Super8, Burn = FilmBurn.Default };

    public FilmGauge Gauge { get; init; } = FilmGauge.Super35;
    public Option<FilmGauge> PrintGauge { get; init; }
    public Vector3 CameraGrain { get; init; } = Vector3.One;
    public Vector3 PrintGrain { get; init; } = Vector3.One;
    public FilmWear Camera { get; init; } = new();
    public FilmWear Print { get; init; } = new();
    public Seq<FilmDodge> Dodging { get; init; }
    public Seq<LightLeak> Leaks { get; init; }

    [Range(0d, 1d)] public float Flicker { get; init; }

    [Range(-4d, 4d)][Usual(0d, 1d)] public float Starting { get; init; }

    [Range(0d, 1e5d)][Usual(1d, 6d)] public float Settling { get; init; } = 1f;

    [Range(0, int.MaxValue)] public int Length { get; init; }

    [Range(-4d, 4d)][Usual(0d, 1d)] public float Ending { get; init; }

    [Range(0d, 1e5d)][Usual(2d, 12d)] public float Slowing { get; init; } = 5f;

    public Option<FilmStop> Stop { get; init; }
    public Option<FilmBurn> Burn { get; init; }

    [Range(0d, 1d)] public float Color { get; init; } = 1f;

    public Coverage Marked { get; init; } = Coverage.Whole;
    public int First { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public int Seed { get; init; }

    public Option<FilmStop> Sticks => Burn.Map(static burn => burn.Stop) || Stop;
    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Gauge.Needs(Clock, Sticks) + new EffectNeeds { Images = Drawings };
    private Seq<string> Drawings => Camera.Drawings + Print.Drawings;
    private Seq<FilmRole> Halos => Process.Print.Stock.Layers.IsEmpty ? [FilmRole.Returned] : [FilmRole.Returned, FilmRole.PrintReturned];

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads.Filter(_ => Burns(Seen(context)).Bind(static burn => burn.Behind).IsNone)
           from places in new Coverage(Marked.Layers + Dodging.Bind(static part => part.Where.Layers)).Reach(context)
           from passes in (from scene in Gauge.Scene(new Picture.Frame(), context, Clock, Sticks)
                           from film in Film(context, scene.Context.Number, [])
                           from reach in reads(film with { Held = [.. film.Held, .. Halos.Map(static role => (role, (Picture)new Picture.Frame()))] })
                           select reach).ToOption()
           select passes + places;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from loaded in Process.Loaded
           from scene in Gauge.Scene(input, context, Clock, Sticks)
           from film in Film(context, scene.Context.Number, Drawings)
           from taken in Exposed(scene, film)
           from halos in context.Window.Traverse(_ => Halo(scene, film)).As()
           let light = taken.Light
           let printed = taken.Film with { Held = [.. film.Held, .. halos.IfNone([])] }
           from passed in Burns(film.Run.Time).Filter(static burn => burn.Behind.IsSome)
               .Traverse(burn => burn.Laid(new Picture.Filtered(light, printed with { Wanted = FilmRole.Transmitted }), context)).As()
           select Some<EffectResult>(context.Encoded(new Picture.Filtered(light, printed with { Held = [.. printed.Held, .. passed.ToSeq().Map(static held => (FilmRole.Transmitted, held))] })));

    public EffectContext After(float mix, EffectContext context) => mix > 0f ? context with { DisplayReferred = true } : context;

    private Fin<(Picture Light, FilmFilter Film)> Exposed((Picture Input, EffectContext Context) scene, FilmFilter film)
        => from guide in Marked.Plane(scene.Input, scene.Context)
           from dodging in Dodging.Traverse(part => part.Stops(scene.Input, scene.Context)).As()
           select (scene.Context.Decoded(scene.Input), film with {
               Run = film.Run with { Guide = guide },
               Dodging = dodging.Head.Map(Picture (first) => dodging.Tail.Fold(first, static (held, part) => held + part).Measured(scene.Context.Extent)),
           });

    private Fin<HashMap<FilmRole, Picture>> Halo((Picture Input, EffectContext Context) scene, FilmFilter film)
        => from whole in scene.Context.Entire(scene.Input)
           from small in Exposed((whole.Input, whole.Context), film with { Run = film.Run with { Extent = whole.Context.Extent, Origin = System.Drawing.Point.Empty } })
           select Halos.Fold(HashMap<FilmRole, Picture>(), (held, role) =>
               held.Add(role, new Picture.Filtered(small.Light, small.Film with { Wanted = role, Held = [.. film.Held, .. held] })));

    private Option<FilmBurn> Burns(NodaTime.Duration time) => Burn.Filter(burn => burn.Stop.Stood(time) > NodaTime.Duration.Zero);

    private Fin<FilmFilter> Film(EffectContext context, int standing, Seq<string> drawings)
        => from run in FilmRun.Of(context, Seen(context), Seed, drawings)
           from heat in Burns(run.Time).Traverse(burn => burn.Heat(context, standing, run, small => new FilmFilter(this, small, context.Working) { Wanted = FilmRole.Heat })).As()
           select new FilmFilter(this, run, context.Working) { Held = [.. heat.Flatten().ToSeq().Map(static held => (FilmRole.Heat, held))] };

    private NodaTime.Duration Seen(EffectContext context) => Burn.Filter(_ => context.Time.IsNone).Map(static burn => burn.Stop.Start + burn.Still).IfNone(() => Clock.At(context).Held);
}
