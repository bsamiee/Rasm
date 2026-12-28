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

    public override string ToString() => $"{Stock}";
}

[Description("The way of light from the scene to the eye: a film, what it is printed on, and the lamp that shows it")]
public sealed record FilmProcess([property: Description("Film in the camera, its exposure and its development")] FilmStage Camera) : IDomains<FilmProcess> {
    private static readonly PixelExtent s_table = PixelExtent.Validated(MediaTypes.film_table_width, MediaTypes.film_table_height).ThrowIfFail();

    public static Seq<DomainRule<FilmProcess>> Domains { get; } = [
        DomainRule.Of(static (FilmProcess state) => state.Print, static state => (FilmStock.Presets.Map(static preset => (FilmStage)preset.Value) + state.Print.ToSeq()).Distinct()),
    ];

    public static FilmProcess Default { get; } = new(FilmStock.Vision3_250d);
    public static FilmProcess Nostalgia { get; } = new(new FilmStage { Stock = FilmStock.Portra400, Stops = 0.7f });
    public static FilmProcess Silver { get; } = new(FilmStock.TriX400);
    public static FilmProcess Slide { get; } = new(FilmStock.Ektachrome100d) { Print = None };
    public static FilmProcess Tungsten { get; } = new(FilmStock.Vision3_500t);
    public static FilmProcess RemovedBacking { get; } = new(Tungsten.Camera with { Backing = 0f });
    public static FilmProcess BleachBypass { get; } = Tungsten with { Print = new FilmStage { Stock = FilmStock.Vision2383, Development = new() { RetainedSilver = 1f } } };
    public static FilmProcess Kodachrome { get; } = new(FilmStock.Kodachrome64) { Print = None };
    public static FilmProcess ThreeStrip { get; } = new(FilmStock.ThreeStrip) { Print = Some<FilmStage>(FilmStock.DyeTransfer) };
    public static FilmProcess CrossProcess { get; } = new(new FilmStage { Stock = FilmStock.Ektachrome100d, Development = new() { Image = FilmImage.Exposed } });
    public static FilmProcess Instant { get; } = new(FilmStock.Instant) { Print = None };
    public static FilmProcess PaperPrint { get; } = new(FilmStock.Portra400) { Print = Some<FilmStage>(FilmStock.ColorPaper), Printing = new() { Enlargement = 8f } };
    public static FilmProcess SilverPrint { get; } = new(FilmStock.TriX400) { Print = Some<FilmStage>(FilmStock.SilverPaper), Printing = new() { Enlargement = 8f } };
    public static FilmProcess Scan { get; } = new(FilmStock.Portra400) { Print = Some<FilmStage>(FilmStock.Scanner) };

    public static Seq<(string Name, FilmProcess Process)> Presets { get; } = [
        (nameof(Default), Default), (nameof(Nostalgia), Nostalgia), (nameof(Silver), Silver), (nameof(Slide), Slide), (nameof(Tungsten), Tungsten), (nameof(RemovedBacking), RemovedBacking),
        (nameof(BleachBypass), BleachBypass), (nameof(Kodachrome), Kodachrome), (nameof(ThreeStrip), ThreeStrip), (nameof(CrossProcess), CrossProcess), (nameof(Instant), Instant),
        (nameof(PaperPrint), PaperPrint), (nameof(SilverPrint), SilverPrint), (nameof(Scan), Scan),
    ];

    [Description("Film, paper or scanner the camera film is printed on. Omit to look through the camera film")]
    public Option<FilmStage> Print { get; init; } = Some<FilmStage>(FilmStock.Vision2383);
    [Description("Lights and lens of the printer")] public FilmPrinting Printing { get; init; } = FilmPrinting.Default;
    [Description("Lamp and lens the last stage is seen by")] public FilmProjection Projection { get; init; } = FilmProjection.Default;

    public override string ToString() => Presets.Find(preset => preset.Process.Equals(this)).Map(static preset => StateShape.Worded(preset.Name)).IfNone(() => $"{Camera}");

    public Fin<ViewTransform> Developed()
        => Table(Gamut.StandardRgb).Map(static table => new ViewTransform(ColorEncoding.LinearSrgb, [new ColorTransform.Film(table)], ColorEncoding.LinearSrgb));

    public Fin<FilmProcess> Admitted()
        => StateLimits.Admitted(this).Bind(static process => Fault.Unless(!process.Camera.Stock.Layers.IsEmpty, ImagingReason.Range, nameof(Camera)).Map(_ => process));

    [Description("Response, curves and dyes of the process, for ColorTransform.Film and FilmProcess.Exposed")]
    public Fin<Picture> Table(Gamut working)
        => Admitted().Map<Picture>(process => new Picture.Generated(s_table, new ProceduralField.FilmTable(process, working)));
}

[Description("The scene photographed on film, printed and shown")]
public sealed record FilmPhotograph(FilmProcess Process) : IEffect<FilmPhotograph>, IDomains<FilmPhotograph> {
    public static Seq<DomainRule<FilmPhotograph>> Domains { get; } = [
        DomainRule.Of(static (FilmPhotograph state) => state.Gauge, static state => FilmGauge.Presets.Offered(state.Gauge)),
        DomainRule.Of(static (FilmPhotograph state) => state.PrintGauge, static state => (FilmGauge.Presets.Map(static preset => preset.Value) + state.PrintGauge.ToSeq()).Distinct()),
    ];

    public static FilmPhotograph Default { get; } = new(FilmProcess.Default);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking) { Gauge = FilmGauge.Still35 };
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten) { Gauge = FilmGauge.Super16, Print = FilmWear.Vintage };
    public static FilmPhotograph RetroGrainy { get; } = new(new FilmProcess(FilmProcess.Tungsten.Camera with { Stops = -2f, Development = new() { Push = 2f } })) { Gauge = FilmGauge.Super8 };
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

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Clock.Needs + new EffectNeeds { Images = Drawings, Time = Sticks.IsSome, Shot = Sticks.IsSome };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Filter(_ => Marked.Layers.IsEmpty).Bind(reads =>
            FilmRun.Of(context, Seen(context), context.Seeded(Seed), [], None).Bind(run => reads(new ImageFilter.Photographed(this, run, context.Working))).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        NodaTime.Duration time = Seen(context);
        return from process in Process.Admitted()
               from scene in Sticks.Map(stop => stop.Scene(input, context, time)).IfNone((input, context))
               from guide in Marked.Plane(input, context)
               from run in FilmRun.Of(context, time, context.Seeded(Seed), Drawings, guide)
               let film = new ImageFilter.Photographed(this, run, context.Working)
               let light = scene.Context.Decoded(scene.Input)
               from passed in Burn.Filter(burn => burn.Behind.IsSome && burn.Stop.Stood(time) > NodaTime.Duration.Zero)
                   .Traverse(burn => burn.Laid(new Picture.Filtered(light, film with { Transmits = true }), context)).As()
               select Some<EffectResult>(context.Encoded(new Picture.Filtered(light, film with { Passed = passed })));
    }

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };

    [Description("Time of the film that shows. A still of film that burns shows it burning")]
    private NodaTime.Duration Seen(EffectContext context) => Burn.Filter(_ => context.Time.IsNone).Map(static burn => burn.Stop.Start + burn.Still).IfNone(() => Clock.At(context).Held);
}
