using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using static UnitsNet.Length;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class FilmImage {
    [Display(Name = "Where light fell")] public static readonly FilmImage Exposed = new(nameof(Exposed));
    [Display(Name = "Where no light fell")] public static readonly FilmImage Unexposed = new(nameof(Unexposed));
}

public sealed record FilmDevelopment(
    [property: Description("Stops of longer development, shorter below 0")][property: Range(-2d, 4d)] float Push = 0f,
    [property: Description("Silver left beside the dye when the bleach is skipped")][property: Range(0d, 1d)] float RetainedSilver = 0f,
    [property: Description("Separation of colors by inhibitors between layers against the published stock")][property: Range(0d, 3d)] float Inhibition = 1f) {
    [Description("Crystals that take the dye. Omit for the stock's own process, choose the other for a cross process")] public Option<FilmImage> Image { get; init; }
    [Description("Time in the developer. Omit for the published one")] public Option<NodaTime.Duration> Time { get; init; }
    [Description("Temperature of the developer. Omit for the published one")] public Option<UnitsNet.Temperature> Temperature { get; init; }
    [Description("Agitation against the published one, 0 for a bath nothing stirs")][Range(0d, 1d)] public float Agitation { get; init; } = 1f;
    [Description("Light a dyed base passes")] public Vector3 Tint { get; init; } = Vector3.One;
    [Description("Light a unit of image passes beyond its own color")] public Vector3 Tone { get; init; } = Vector3.One;
}

public sealed record FilmSpectrum(UnitsNet.Length Shortest, UnitsNet.Length Interval, Seq<float> Values);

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

public sealed record FilmProcess([property: Description("Stock in the camera")] FilmStock Camera) : IDomains<FilmProcess> {
    private static readonly PixelExtent s_table = PixelExtent.Validated((int)MediaTypes.film_table_width, (int)MediaTypes.film_table_height).ThrowIfFail();

    public static Seq<DomainRule<FilmProcess>> Domains { get; } = [
        DomainRule.Of(static (FilmProcess state) => state.Exposure, static _ => Scale.Free.Within(-8d, 8d) with { Usual = Some((-2d, 4d)) }),
        DomainRule.Of(static (FilmProcess state) => state.Print, static _ => toSeq(FilmStock.Items)),
        DomainRule.Of(static (FilmProcess state) => state.Crystals, static _ => toSeq(FilmStock.Items)),
        DomainRule.Of(static (FilmProcess state) => state.Halation, static _ => toSeq(FilmStock.Items)),
        .. DomainRule.Each(static (FilmProcess state) => state.PrinterPoints, static _ => Scale.Free.Within(-25d, 25d), static light => light.X, static light => light.Y, static light => light.Z),
    ];

    public static FilmProcess Default { get; } = new(FilmStock.Vision3Daylight250);
    public static FilmProcess Nostalgia { get; } = new(FilmStock.Portra400) { Exposure = 0.7f };
    public static FilmProcess Silver { get; } = new(FilmStock.TriX400);
    public static FilmProcess Slide { get; } = new(FilmStock.Ektachrome100) { Print = None };
    public static FilmProcess Tungsten { get; } = new(FilmStock.Vision3Tungsten500);
    public static FilmProcess RemovedBacking { get; } = Tungsten with { Backing = 0f };
    public static FilmProcess BleachBypass { get; } = Tungsten with { Positive = new(RetainedSilver: 1f) };
    public static FilmProcess Kodachrome { get; } = new(FilmStock.Kodachrome64) { Print = None };
    public static FilmProcess ThreeStrip { get; } = new(FilmStock.ThreeStrip) { Print = FilmStock.DyeTransfer };
    public static FilmProcess CrossProcess { get; } = new(FilmStock.Ektachrome100) { Negative = new() { Image = FilmImage.Exposed } };
    public static FilmProcess Instant { get; } = new(FilmStock.Instant) { Print = None };
    public static FilmProcess PaperPrint { get; } = new(FilmStock.Portra400) { Print = FilmStock.ColorPaper, Enlargement = 8f };
    public static FilmProcess SilverPrint { get; } = new(FilmStock.TriX400) { Print = FilmStock.SilverPaper, Enlargement = 8f };
    public static FilmProcess Scan { get; } = new(FilmStock.Portra400) { Print = FilmStock.Scanner };

    public static Seq<(string Name, FilmProcess Process)> Presets { get; } = [
        (nameof(Default), Default), (nameof(Nostalgia), Nostalgia), (nameof(Silver), Silver), (nameof(Slide), Slide), (nameof(Tungsten), Tungsten), (nameof(RemovedBacking), RemovedBacking),
        (nameof(BleachBypass), BleachBypass), (nameof(Kodachrome), Kodachrome), (nameof(ThreeStrip), ThreeStrip), (nameof(CrossProcess), CrossProcess), (nameof(Instant), Instant),
        (nameof(PaperPrint), PaperPrint), (nameof(SilverPrint), SilverPrint), (nameof(Scan), Scan),
    ];

    [Description("Stock the camera film is printed on. Omit to look through the camera film")] public Option<FilmStock> Print { get; init; } = FilmStock.Vision2383;
    [Description("Stops of exposure over the metered one")] public float Exposure { get; init; }
    [Description("Light of the scene. Omit for the light the stock is balanced for")] public Option<UnitsNet.Temperature> Illuminant { get; init; }
    [Description("Even light given to the camera film as a share of middle gray")][Range(0d, 1d)] public float Flash { get; init; }
    [Description("Antihalation backing against the published stock, 0 once it is removed")][Range(0d, 4d)] public float Backing { get; init; } = 1f;
    [Description("Development of the camera film")] public FilmDevelopment Negative { get; init; } = new();
    [Description("Development of the print")] public FilmDevelopment Positive { get; init; } = new();
    [Description("Red, green and blue printer lights over the timed ones, 12 points to a stop")] public Vector3 PrinterPoints { get; init; }
    [Description("Share of the exposure and color error of a gray card that the printer corrects")][Range(0d, 1d)] public float Timing { get; init; } = 1f;
    [Description("Share of the drift from gray between shadows and highlights that is corrected")][Range(0d, 1d)] public float Tracking { get; init; } = 0.8f;
    [Description("Light of the projector")][Range(2000d, 10_000d)] public UnitsNet.Temperature Lamp { get; init; } = UnitsNet.Temperature.FromKelvins(5400);
    [Description("Share of the lamp's color the eye takes for white")][Range(0d, 1d)] public float Adaptation { get; init; } = 1f;
    [Description("Stops of light over the one that shows clear film as white")][Range(-4d, 4d)] public float Projection { get; init; }
    [Description("Stray light on the screen as a share of white")][Range(0d, 0.1d)] public float Flare { get; init; } = 0.002f;
    [Description("Deviation of the core of the spot the projector or scanner lens draws on the film")][Range(0d, 1e-4d)] public UnitsNet.Length Lens { get; init; } = FromMicrometers(3.7d);
    [Description("Stock whose crystals form the image. Omit for the camera film's own")] public Option<FilmStock> Crystals { get; init; }
    [Description("Stock whose base and backing return light. Omit for the camera film's own")] public Option<FilmStock> Halation { get; init; }
    [Description("Size of the crystals against their stock's, as a narrower gauge shows them larger")][Range(0d, 10d)] public float CrystalSize { get; init; } = 1f;
    [Description("Size of the halo against its stock's")][Range(0d, 10d)] public float HalationSize { get; init; } = 1f;
    [Description("Duration of the exposure. Film loses effect past one second")] public Option<NodaTime.Duration> ExposureTime { get; init; }
    [Description("Stops of light over the print the timing gives")][Range(-8d, 8d)] public float PrintExposure { get; init; }
    [Description("Duration of the exposure of the print")] public Option<NodaTime.Duration> PrintTime { get; init; }
    [Description("Even light given to the print as a share of the exposure for middle gray")][Range(0d, 1d)] public float PrintFlash { get; init; }
    [Description("Contrast of the paper against its published grade")][Range(0.2d, 5d)] public float Grade { get; init; } = 1f;
    [Description("Size of the print over the film it is made from")][Range(0.1d, 100d)] public float Enlargement { get; init; } = 1f;
    [Description("Measured power of the light of the scene, used in place of its temperature")] public Option<FilmSpectrum> SceneSpectrum { get; init; }
    [Description("Measured power of the printer lamp")] public Option<FilmSpectrum> PrinterSpectrum { get; init; }
    [Description("Measured power of the projector lamp, used in place of its temperature")] public Option<FilmSpectrum> ProjectorSpectrum { get; init; }

    public Fin<ViewTransform> Developed()
        => Table(Gamut.StandardRgb).Map(static table => new ViewTransform(ColorMetadata.LinearSrgb.Encoding, [new ColorTransform.Film(table)], ColorMetadata.LinearSrgb.Encoding));

    public Fin<Picture> Developed(Picture photograph, PixelExtent extent, Option<FilmFrame> frame = default, Option<Gamut> working = default, Point origin = default,
        Option<FilmExposureSource> exposure = default, uint stream = 0u)
        => from held in frame.IfNone(FilmFrame.Cinema35).Admitted()
           let gamut = working.IfNone(Gamut.StandardRgb)
           from table in Table(gamut)
           let film = new Picture.Filtered(photograph, new ImageFilter.Film(table, held.InStage(), extent, held.Seeded(stream)) {
               Printed = Print.IsSome, Enlargement = Enlargement, Origin = origin, Exposure = exposure.IfNone(static () => new FilmExposureSource.Scene()), Output = ColorEncoding.Linear(gamut),
           })
           select held.Shown(film, held.Wear.Choose(static wear => wear.InGate()), Print.IfNone(Camera), extent, origin, stream);

    public Fin<FilmProcess> Admitted()
        => from process in FilmLimits.Admitted(this)
           from scene in Fault.Unless(Illuminant.ForAll(static light => (double)light.Kelvins is >= 1000d and <= 25_000d), ImagingReason.Range, Illuminant)
           select process;

    internal Fin<Picture> Table(Gamut working)
        => Admitted().Map<Picture>(process => new Picture.Generated(s_table, new ProceduralField.FilmTable(process, working)));
}
