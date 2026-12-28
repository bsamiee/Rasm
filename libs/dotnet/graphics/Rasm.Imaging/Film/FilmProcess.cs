using System.ComponentModel;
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

[Description("What a photograph is at one point of its way from the camera film to the screen")]
public enum FilmRole {
    [Description("Exposure the layers hold beside the scene, as of the first half of a double exposure. The leaks give it otherwise")] Exposed,
    [Description("Response, curves and dyes of the process, as FilmProcess.Table gives them")] Table,
    [Description("Exposure of each layer of the camera film, 1 for the metered middle gray")] Light,
    [Description("Dye density of the camera film with its grain and wear, neutral density in alpha")] Negative,
    [Description("Dye density of the print with its grain and wear, neutral density in alpha")] Print,
    [Description("Light the last film lets through, 1 for no film, with the share of film in alpha")] Transmitted,
    [Description("Light on the screen, before the lens softens it")] Projected,
    [Description("Finished picture")] Picture,
    [Description("Heat, gelatin and hole of film that burns, over the whole frame. That of a small picture of the frame lets any size and any part of it burn alike")] Heat,
    [Description("Light the base of the camera film returns to its layers, over the whole frame. That of a small picture of the frame leaves a part of it to read what is near alone")] Returned,
    [Description("The same light in the print")] PrintReturned,
}

[Description("Light a film is exposed to")]
public closed record FilmLight {
    [Description("The picture, in linear light")] public sealed record Color : FilmLight;
    [Description("Exposure of each layer, which the picture holds as FilmRole.Light gives it")] public sealed record Layers : FilmLight;
    [Description("A spectral render in place of the color of the picture, whose alpha stays")]
    public sealed record Spectrum(
        [property: Description("Picture.Of a texture with a slice for each wavelength: the reflectance of what is seen, or where it is radiant the exposure in J/(m² µm)")] Picture Slices,
        [property: Description("Wavelength of the first slice")] UnitsNet.Length Shortest,
        [property: Description("Step from one slice to the next")] UnitsNet.Length Interval,
        bool Radiant = false) : FilmLight;
}

[Description("Part of a print given more or less printer light than the rest. Less light dodges it, which lightens the print of a negative, and more light burns it in")]
public sealed record FilmDodge([property: Description("Where the light changes")] Coverage Where) {
    public static FilmDodge Default { get; } = new(Coverage.Center);

    [Description("Stops of printer light beside what the print gets, below 0 to dodge and above 0 to burn in")][Range(-8d, 8d)] [Usual(-2d, 2d)] public float Light { get; init; } = -0.5f;
    [Description("The same of red, green and blue light alone, as a filter over the place gives them")][Range(-8d, 8d)] [Usual(-1d, 1d)] public Vector3 Filter { get; init; }
    [Description("Stops of contrast, above 0 as a harder paper gives it")][Range(-4d, 4d)] [Usual(-1d, 1d)] public float Contrast { get; init; }

    [Description("Stops of red, green and blue printer light at each place, then of contrast")]
    internal Fin<Field> Stops(Picture input, EffectContext context) {
        Field whole = new Vector4(new Vector3(Light) + Filter, Contrast);
        return Where.Plane(input, context).Map(place => place.Map(plane => Field.Of(Some(plane)).X * whole).IfNone(whole));
    }
}

public sealed partial record FilmStage {
    [Description("The stock exposed as metered and developed as published")]
    public static implicit operator FilmStage(FilmStock stock) => new() { Stock = stock };

    static Option<string> INamedValues<FilmStage>.Described(FilmStage value) => value.Stock.Layers.IsEmpty ? nameof(None) : StateShape.Of<FilmStock>().Named(value.Stock);
}

public sealed partial record FilmProcess {
    private static readonly PixelExtent s_table = PixelExtent.Validated(FilmTypes.imaging_film_table_width, FilmTypes.imaging_film_table_height).ThrowIfFail();

    public static Seq<DomainRule<FilmProcess>> Domains { get; } = [
        DomainRule.Of(static (FilmProcess state) => state.Print, static state => new FilmStage().Cons(FilmStock.Presets.Map(static preset => (FilmStage)preset.Value)).Add(state.Print).Distinct()),
    ];

    static Option<string> INamedValues<FilmProcess>.Described(FilmProcess value)
        => Presets.Exists(preset => preset.Value == value) ? None : StateShape.Of<FilmStage>().Named(value.Camera);

    [Description("Whether there is film in the camera")]
    internal Fin<Unit> Loaded => Fault.Unless(!Camera.Stock.Layers.IsEmpty, ImagingReason.Missing, nameof(Camera));

    [Description("The process as a view of scene light, pixel by pixel. FilmPhotograph adds the grain, the halo and the wear")]
    public Fin<ViewTransform> Developed()
        => Table(Gamut.StandardRgb).Map(static table => new ViewTransform(ColorEncoding.LinearSrgb, [new ColorTransform.Film(table)], ColorEncoding.LinearSrgb));

    [Description("Response, curves and dyes of the process, for ColorTransform.Film and FilmRole.Table")]
    public Fin<Picture> Table(Gamut working)
        => from admitted in Domain.Admitted(this)
           from loaded in Loaded
           select (Picture)new Picture.Generated(s_table, new FilmTable(this, working));
}

public sealed record FilmTable(FilmProcess Process, Gamut Working) : PictureGenerator;

[Description("A picture photographed on film, and shown")]
public sealed record FilmFilter(FilmPhotograph Film, FilmRun Run, Gamut Working) : ImageFilter {
    [Description("What the film is exposed to")] public FilmLight Light { get; init; } = new FilmLight.Color();
    [Description("Stops of red, green and blue printer light added to each place of the print, and stops of contrast in alpha, as FilmPhotograph.Dodging states them")] public Option<Picture> Dodging { get; init; }
    [Description("What a caller holds already, each in place of all that leads to it")] public HashMap<FilmRole, Picture> Held { get; init; }
    [Description("What to give")] public FilmRole Wanted { get; init; } = FilmRole.Picture;
    [Description("Whether exposure, dodging, negative and print lie straight in their frame, as in a scan. Else they lie as the gate that shows the film holds this frame, and one given back makes the picture of the whole run")]
    public bool Straight { get; init; }
}

[Description("The scene photographed on film, printed and shown")]
public sealed record FilmPhotograph(FilmProcess Process) : IEffect<FilmPhotograph> {
    public static FilmPhotograph Default { get; } = new(FilmProcess.Default);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten) { Gauge = FilmGauge.Super16, Print = FilmWear.Vintage };
    public static FilmPhotograph RetroGrainy { get; } = new(FilmProcess.Tungsten with {
        Camera = FilmProcess.Tungsten.Camera with { Stops = -2f, Development = new() { Push = 2f } },
    }) { Gauge = FilmGauge.Super8 };
    [Description("A silver print with its middle held back and its edges burned in")]
    public static FilmPhotograph Dodged { get; } = new(FilmProcess.SilverPrint) { Gauge = FilmGauge.Still35, Dodging = [FilmDodge.Default, new(Coverage.Edges) { Light = 0.6f }] };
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

    [Description("Parts of the print dodged or burned in, each in a place of its own. Read where the process prints")] public Seq<FilmDodge> Dodging { get; init; }

    [Description("Light that reached the camera film past the lens")] public Seq<LightLeak> Leaks { get; init; }
    [Description("Deviation of the exposure from frame to frame in stops")][Range(0d, 1d)] public float Flicker { get; init; }

    [Description("Extra stops of exposure on the first frame as the camera comes up to speed")]
    [Range(-4d, 4d)] [Usual(0d, 1d)] public float Starting { get; init; }
    [Description("Frames for that extra exposure to fall to a quarter, 0 for one")][Range(0d, 1e5d)] [Usual(1d, 6d)] public float Settling { get; init; } = 1f;
    [Description("Frames in the shot, 0 for an unknown end")][Range(0, int.MaxValue)] public int Length { get; init; }
    [Description("Extra stops of exposure on the last frame as the camera slows down")][Range(-4d, 4d)] [Usual(0d, 1d)] public float Ending { get; init; }
    [Description("Frames over which that exposure rises, 0 for the last frame alone")][Range(0d, 1e5d)] [Usual(2d, 12d)] public float Slowing { get; init; } = 5f;

    [Description("Film that sticks in the projector and stands there. A burn states a stop of its own")] public Option<FilmStop> Stop { get; init; }
    [Description("Film that sticks in the projector and burns. Its gauge and strip are those of the photograph")] public Option<FilmBurn> Burn { get; init; }

    [Description("Share of the film's own color and tone, 0 keeps the picture's color and takes the texture of the film alone")][Range(0d, 1d)] public float Color { get; init; } = 1f;

    [Description("Where scattered marks fall. A mask keeps a face clean of them")] public Coverage Marked { get; init; } = Coverage.Whole;

    [Description("Number the first frame of the shot has on the strip")] public int First { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public int Seed { get; init; }

    [Description("How the film sticks, as its burn says where it has one")]
    public Option<FilmStop> Sticks => Burn.Map(static burn => burn.Stop) || Stop;

    private Seq<string> Drawings => Camera.Drawings + Print.Drawings;

    [Description("Light the base of each film returns")]
    private Seq<FilmRole> Halos => Process.Print.Stock.Layers.IsEmpty ? [FilmRole.Returned] : [FilmRole.Returned, FilmRole.PrintReturned];

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Gauge.Needs(Clock, Sticks) + new EffectNeeds { Images = Drawings };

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

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };

    [Description("Light of a scene, and the film it falls on with its marks and its dodged places")]
    private Fin<(Picture Light, FilmFilter Film)> Exposed((Picture Input, EffectContext Context) scene, FilmFilter film)
        => from guide in Marked.Plane(scene.Input, scene.Context)
           from dodging in Dodging.Traverse(part => part.Stops(scene.Input, scene.Context)).As()
           select (scene.Context.Decoded(scene.Input), film with {
               Run = film.Run with { Guide = guide },
               Dodging = Some(dodging).Filter(static parts => !parts.IsEmpty).Map(Picture (parts) => parts.Reduce(static (held, part) => held + part).Measured(scene.Context.Extent)),
           });

    [Description("Light the base of each film returns, from a small picture of the whole frame")]
    private Fin<HashMap<FilmRole, Picture>> Halo((Picture Input, EffectContext Context) scene, FilmFilter film)
        => from whole in scene.Context.Entire(scene.Input)
           from small in Exposed((whole.Input, whole.Context), film with { Run = film.Run with { Extent = whole.Context.Extent, Origin = System.Drawing.Point.Empty } })
           select Halos.Fold(HashMap<FilmRole, Picture>(), (held, role) =>
               held.Add(role, new Picture.Filtered(small.Light, small.Film with { Wanted = role, Held = [.. film.Held, .. held] })));

    private Option<FilmBurn> Burns(NodaTime.Duration time) => Burn.Filter(burn => burn.Stop.Stood(time) > NodaTime.Duration.Zero);

    private Fin<FilmFilter> Film(EffectContext context, int standing, Seq<string> drawings)
        => from run in FilmRun.Of(context, Seen(context), context.Seeded(Seed), drawings, None)
           from heat in Burns(run.Time).Traverse(_ => FilmBurn.Heat(context, standing, run, small => new FilmFilter(this, small, context.Working) { Wanted = FilmRole.Heat })).As()
           select new FilmFilter(this, run, context.Working) { Held = [.. heat.Flatten().ToSeq().Map(static held => (FilmRole.Heat, held))] };

    [Description("Time of the film that shows. A still of film that burns shows it burning")]
    private NodaTime.Duration Seen(EffectContext context) => Burn.Filter(_ => context.Time.IsNone).Map(static burn => burn.Stop.Start + burn.Still).IfNone(() => Clock.At(context).Held);
}
