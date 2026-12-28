using System.ComponentModel;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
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

[SmartEnum<string>]
public sealed partial class FilmSlices {
    public static readonly FilmSlices Reflectance = new(nameof(Reflectance));
    public static readonly FilmSlices Radiance = new(nameof(Radiance));
}

public sealed record FilmCapture(FilmSlices Holding, UnitsNet.Length Shortest, UnitsNet.Length Interval) {
    [Description("Stops of exposure over the other frames")] public float Flicker { get; init; }
}

public closed record FilmExposureSource {
    public sealed record Scene : FilmExposureSource;
    public sealed record SceneWithLeak(Picture IntegratedLayerLeak) : FilmExposureSource;
    public sealed record IntegratedLayers : FilmExposureSource;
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
        => Table(Gamut.StandardRgb).Map(static table => new ViewTransform(ColorMetadata.LinearSrgb.Encoding, [new ColorTransform.Film(table)], ColorMetadata.LinearSrgb.Encoding));

    public Fin<Picture> Developed(Picture photograph, PixelExtent extent, Option<FilmFrame> frame = default, Option<Gamut> working = default, Point origin = default,
        Option<FilmExposureSource> exposure = default, uint stream = 0u)
        => from held in frame.IfNone(FilmFrame.Cinema35).Admitted()
           let gamut = working.IfNone(Gamut.StandardRgb)
           from table in Table(gamut)
           let film = new Picture.Filtered(photograph, new ImageFilter.Film(table, held.InStage(), extent, held.Seeded(stream)) {
               Printed = Print.IsSome, Enlargement = Printing.Enlargement, Origin = origin, Exposure = exposure.IfNone(static () => new FilmExposureSource.Scene()), Output = ColorEncoding.Linear(gamut),
           })
           select held.Shown(film, held.Wear.Choose(static wear => wear.InGate()), Print.IfNone(Camera).Stock, extent, origin, stream);

    public Fin<FilmProcess> Admitted()
        => StateLimits.Admitted(this).Bind(static process => Fault.Unless(!process.Camera.Stock.Layers.IsEmpty, ImagingReason.Range, nameof(Camera)).Map(_ => process));

    internal Fin<Picture> Table(Gamut working)
        => Admitted().Map<Picture>(process => new Picture.Generated(s_table, new ProceduralField.FilmTable(process, working)));
}

public sealed record FilmPhotograph(FilmProcess Process, FilmFrame Frame) : IEffect<FilmPhotograph> {
    public static FilmPhotograph Default { get; } = new(FilmProcess.Default, FilmFrame.Cinema35);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia, FilmFrame.Still35);
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide, FilmFrame.Still35);
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking, FilmFrame.Still35);
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten, FilmFrame.Super16 with { PrintWear = FilmWear.Vintage, Gate = FilmGate.Default });
    public static FilmPhotograph RetroGrainy { get; } = new(new FilmProcess(FilmProcess.Tungsten.Camera with { Stops = -2f, Development = new() { Push = 2f } }), FilmFrame.Super8);
    public static FilmPhotograph Damaged { get; } = new(FilmProcess.Default, FilmFrame.Cinema35 with { CameraWear = FilmWear.Dusty, PrintWear = FilmWear.Damaged, Gate = FilmGate.Default });

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        return Process.Developed(context.Decoded(input), extent, Frame.At(Clock.At(context).Held), context.Working, origin, stream: context.Stream).Map(picture => Some<EffectResult>(context.Encoded(picture)));
    }

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilmLimits {
    internal static Fin<T> Admitted<T>(T state) where T : notnull
        => Property.Derived<T>().Choose(control => control.Number(state).Bind(number => control.Measure(state).Bind(scale => scale.Nearest(number).Refusal))).Head
            .Match<Fin<T>>(Some: error => Fault.Of(ImagingReason.Range, state, inner: error), None: () => state);
}
