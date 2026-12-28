using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;
using static UnitsNet.Length;

namespace Rasm.Imaging.Tone;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STOCKS]

[SmartEnum<string>]
public sealed partial class FilmStock {
    [Display(Name = "Vision3 500T")] public static readonly FilmStock Vision3Tungsten500 = new(nameof(Vision3Tungsten500));
    [Display(Name = "Vision3 250D")] public static readonly FilmStock Vision3Daylight250 = new(nameof(Vision3Daylight250));
    [Display(Name = "Ektachrome 100D")] public static readonly FilmStock Ektachrome100 = new(nameof(Ektachrome100));
    [Display(Name = "Portra 400")] public static readonly FilmStock Portra400 = new(nameof(Portra400));
    [Display(Name = "Ektar 100")] public static readonly FilmStock Ektar100 = new(nameof(Ektar100));
    [Display(Name = "Tri-X 400")] public static readonly FilmStock TriX400 = new(nameof(TriX400));
    [Display(Name = "Vision 2383")] public static readonly FilmStock Vision2383 = new(nameof(Vision2383));
    [Display(Name = "Kodachrome 64")] public static readonly FilmStock Kodachrome64 = new(nameof(Kodachrome64));
    [Display(Name = "Three-strip negative")] public static readonly FilmStock ThreeStrip = new(nameof(ThreeStrip));
    [Display(Name = "Dye transfer print")] public static readonly FilmStock DyeTransfer = new(nameof(DyeTransfer));
    [Display(Name = "Color infrared")] public static readonly FilmStock ColorInfrared = new(nameof(ColorInfrared));
    [Display(Name = "Instant print")] public static readonly FilmStock Instant = new(nameof(Instant));
    [Display(Name = "Color paper")] public static readonly FilmStock ColorPaper = new(nameof(ColorPaper));
    [Display(Name = "Silver paper")] public static readonly FilmStock SilverPaper = new(nameof(SilverPaper));
    [Display(Name = "Inverting scanner")] public static readonly FilmStock Scanner = new(nameof(Scanner));
}

// --- [PROCESSING]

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
    public sealed record SceneWithLeak(PixelPass IntegratedLayerLeak) : FilmExposureSource;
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

    public Fin<PixelPass> Developed(PixelPass photograph, PixelExtent extent, Option<FilmFrame> frame = default, Option<Gamut> working = default, Point origin = default,
        Option<FilmExposureSource> exposure = default)
        => from held in frame.IfNone(FilmFrame.Cinema35).Admitted()
           let gamut = working.IfNone(Gamut.StandardRgb)
           from table in Table(gamut)
           let film = new PixelPass.Filtered(photograph, new ImageFilter.Film(table, held.InStage(), extent) {
               Printed = Print.IsSome, Enlargement = Enlargement, Origin = origin, Exposure = exposure.IfNone(static () => new FilmExposureSource.Scene()), Output = ColorEncoding.Linear(gamut),
           })
           select held.Shown(film, held.Wear.Choose(static wear => wear.InGate()), Print.IfNone(Camera), extent, origin);

    public Fin<FilmProcess> Admitted()
        => from process in FilmLimits.Admitted(this)
           from scene in Fault.Unless(Illuminant.ForAll(static light => (double)light.Kelvins is >= 1000d and <= 25_000d), ImagingReason.Range, Illuminant)
           select process;

    internal Fin<PixelPass> Table(Gamut working)
        => Admitted().Map<PixelPass>(process => new PixelPass.Generated(s_table, new ProceduralField.FilmTable(process, working)));
}

// --- [FRAMES]

public sealed record FilmFrame(
    [property: Description("Width of the picture on the film")][property: Range(1e-3d, 0.3d)] UnitsNet.Length Width,
    [property: Description("Travel of the film from frame to frame")][property: Range(1e-3d, 0.3d)] UnitsNet.Length Pitch) {
    public static FilmFrame Still35 { get; } = new(FromMillimeters(36), FromMillimeters(38)) { Travel = Angle.FromDegrees(90) };
    public static FilmFrame Cinema35 { get; } = new(FromMillimeters(24.89), FromMillimeters(19));
    public static FilmFrame Super16 { get; } = new(FromMillimeters(12.52), FromMillimeters(7.62));
    public static FilmFrame Super8 { get; } = new(FromMillimeters(5.79), FromMillimeters(4.234)) { Rate = 18f };
    public static FilmFrame Medium645 { get; } = new(FromMillimeters(56), FromMillimeters(45));

    [Description("Direction in the picture in which the next frame lies, 0 below it and a quarter turn beside it")][Range(-double.Pi, double.Pi)] public Angle Travel { get; init; }
    [Description("Grain of the fast, medium and slow crystals of the camera film against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan")]
    public Vector3 CameraGrain { get; init; } = Vector3.One;
    [Description("Grain of the fast, medium and slow crystals of the print")] public Vector3 PrintGrain { get; init; } = Vector3.One;
    [Description("Swing of the exposure from frame to frame in stops")][Range(0d, 4d)] public float Flicker { get; init; }
    [Description("Light that reached the camera film past the lens")] public Seq<FilmLeak> Leaks { get; init; }
    [Description("Wear of the camera film, which prints light where it blocks light")] public Option<FilmWear> CameraWear { get; init; }
    [Description("Wear of the film in the projector")] public Option<FilmWear> PrintWear { get; init; }
    [Description("Gate the picture is shown through. Omit to hold it still and whole")] public Option<FilmGate> Gate { get; init; }
    [Description("Share of the film's own color and tone, 0 keeps the picture's color and takes the texture of the film alone")][Range(0d, 1d)] public float Color { get; init; } = 1f;
    [Description("Frames each second")][Range(1d, 120d)] public float Rate { get; init; } = 24f;
    [Description("Number of the frame on the strip")][Range(0, int.MaxValue)] public int Index { get; init; }
    public int Seed { get; init; }

    internal Seq<FilmWear> Wear => CameraWear.ToSeq() + PrintWear.ToSeq();

    public FilmFrame At(NodaTime.Duration time) => this with { Index = int.CreateSaturating(Index + double.Floor(double.Max(time.TotalSeconds, 0d) * Rate + 1d / 256d)) };

    internal FilmFrame InStage() => this with { CameraWear = CameraWear.Bind(static wear => wear.OnStrip()), PrintWear = PrintWear.Bind(static wear => wear.OnStrip()), Gate = None };

    internal Fin<FilmFrame> Admitted()
        => from frame in FilmLimits.Admitted(this)
           from grain in Fault.Unless(Vector3.GreaterThanOrEqualAll(Vector3.Min(CameraGrain, PrintGrain), Vector3.Zero), ImagingReason.Range, (CameraGrain, PrintGrain))
           from count in Fault.Unless(Leaks.Count <= FilmLeak.Most, ImagingReason.Miscounted, Leaks.Count)
           from leaks in Leaks.Traverse(static held => held.Admitted()).As()
           from wear in Wear.Traverse(static held => held.Admitted()).As()
           from gate in Gate.Traverse(static held => FilmLimits.Admitted(held)).As()
           select frame;

    internal PixelPass Shown(PixelPass picture, Seq<FilmWear> wear, FilmStock stock, PixelExtent extent, Point origin) {
        PixelPass worn = wear.Choose(static held => held.OnStrip())
            .Fold(picture, (under, held) => new PixelPass.Filtered(under, new ImageFilter.FilmDamage(stock, held, this, extent) { Origin = origin }));
        Option<FilmWear> sitting = wear.Choose(static held => held.InGate()).Fold(Option<FilmWear>.None, static (held, next)
            => Some(held.Map(first => first with { Marks = first.Marks + next.Marks, Events = first.Events + next.Events }).IfNone(next)));
        return Gate.IsNone && sitting.IsNone ? worn
            : new PixelPass.Filtered(worn, new ImageFilter.FilmGate(Gate.IfNone(FilmGate.Still), sitting.IfNone(new FilmWear([])), this, extent) { Origin = origin });
    }
}

public sealed record FilmSpan(
    [property: Description("Frame it begins at")] int First = 0,
    [property: Description("Frames it lasts, 0 to the end of the reel")][property: Range(0, int.MaxValue)] int Count = 0,
    [property: Description("Frames over which it comes in, and over which it goes")][property: Range(0d, 1e5d)] float Fade = 0f);

public sealed record FilmSlip(
    [property: Description("Frame at which the film slips")] int Frame,
    [property: Description("Frames it slips by")][property: Range(-100d, 100d)] float Distance,
    [property: Description("Frames over which the picture comes back, 0 where nobody frames it again")][property: Range(0d, 1e5d)] float Settling = 0f);

public sealed record FilmGate(
    [property: Description("Deviation of the picture across the film")][property: Range(0d, 1e-3d)] UnitsNet.Length Across,
    [property: Description("Deviation of the picture along the film")][property: Range(0d, 1e-3d)] UnitsNet.Length Along) {
    public static FilmGate Default { get; } = new(FromMicrometers(6), FromMicrometers(6)) {
        Opening = 0.97f, Corner = FromMillimeters(0.4), Edge = FromMicrometers(120), Jump = FromMicrometers(4), Breathing = FromMicrometers(20),
    };
    public static FilmGate Still { get; } = new(default, default);

    [Description("Size of the opening against the picture. Past 1 the line between frames shows")][Range(0d, 2d)] public float Opening { get; init; } = 1f;
    [Description("Radius of the corners of the opening")][Range(0d, 1e-2d)] public UnitsNet.Length Corner { get; init; }
    [Description("Blur of the edge of the opening")][Range(0d, 1e-3d)] public UnitsNet.Length Edge { get; init; }
    [Description("Place of the picture across the film, as it is framed")][Range(-0.1d, 0.1d)] public UnitsNet.Length ShiftAcross { get; init; }
    [Description("Place of the picture along the film, as it is framed")][Range(-0.1d, 0.1d)] public UnitsNet.Length ShiftAlong { get; init; }
    [Description("Changes of the picture's place and focus per second")][Range(0d, 1000d)] public float Rate { get; init; } = 3f;
    [Description("Deviation of the step from frame to frame")][Range(0d, 5e-3d)] public UnitsNet.Length Jump { get; init; }
    [Description("Loop the projector lost")] public Option<FilmSlip> Slip { get; init; }
    [Description("Deviation of the film out of the plane in focus")][Range(0d, 1e-3d)] public UnitsNet.Length Breathing { get; init; }
    [Description("Blur for each unit out of focus, the reciprocal of the f-number")][Range(0d, 1d)] public float Defocus { get; init; } = 0.3f;
    [Range(1e-3d, 1d)] public UnitsNet.Length FocalLength { get; init; } = FromMillimeters(50);
    [Description("Travel of a shadow across the picture for each unit of height, the slant of the lamp")] public Vector2 Lamp { get; init; } = new(0.6f, 0.4f);
    [Description("Deviation of the lamp's light from frame to frame in stops")][Range(0d, 8d)] public float Flicker { get; init; }
    [Description("Changes of that light each second")][Range(0d, 1000d)] public float Flutter { get; init; } = 12f;
}

// --- [LEAKS]

public sealed record FilmLeak {
    internal const int Most = 16;

    public static FilmLeak CameraBack { get; } = new();
    public static FilmLeak EdgeFog { get; } = new() {
        Place = FilmPlace.Strip, Span = new(Count: 72, Fade: 24f), Exposure = 12f, Transmission = 0.4f, Scatter = FromMillimeters(90), Width = FromMillimeters(30), Distance = FromMillimeters(2.5),
        Reach = FromMillimeters(3.8), Variation = 0.8f, Interval = 9f, Openings = 5,
    };
    public static FilmLeak RollEnd { get; } = new() {
        Place = FilmPlace.Strip, Exposure = 400f, Back = false, Transmission = 0.55f, Angle = Angle.FromDegrees(90), Scatter = default, Width = FromMeters(1), Distance = FromMillimeters(4),
        Reach = FromMillimeters(11), Variation = 0f, Openings = 1,
    };

    [Description("Whether the gaps stay with the camera, or the strip took the light before it ran")] public FilmPlace Place { get; init; } = FilmPlace.Gate;
    [Description("Frames the light falls on")] public FilmSpan Span { get; init; } = new();
    [Description("Color of the light outside, linear")] public Vector3 Color { get; init; } = new(1f, 0.95f, 0.86f);
    [Description("Exposure right at a gap, 1 for the metered middle gray")][Range(0d, 65504d)] public float Exposure { get; init; } = 24f;
    [Description("Light through the base, which red takes first, in place of light on the emulsion")] public bool Back { get; init; } = true;
    [Description("Share of the light each layer passes to the next")][Range(0d, 1d)] public float Transmission { get; init; } = 0.29f;
    [Description("Side the gaps lie on, 0 for the left one. On the strip a quarter turn is the end of a roll")][Range(-double.Tau, double.Tau)] public Angle Angle { get; init; }
    [Description("Middle of the gaps along that side, from the middle of the frame")][Range(-1d, 1d)] public UnitsNet.Length Along { get; init; }
    [Description("Length over which the gaps lie")][Range(0d, 10d)] public UnitsNet.Length Scatter { get; init; } = FromMillimeters(18);
    [Description("Length of the widest gap")][Range(0d, 1d)] public UnitsNet.Length Width { get; init; } = FromMillimeters(6.5);
    [Description("Way from a gap to the edge of the frame, which softens the ends of its light")][Range(1e-6d, 1d)] public UnitsNet.Length Distance { get; init; } = FromMillimeters(0.9);
    [Description("Distance over which the film takes all but 1/e of the light")][Range(1e-6d, 10d)] public UnitsNet.Length Reach { get; init; } = FromMillimeters(5.6);
    [Description("Share by which gaps differ in length and light")][Range(0d, 1d)] public float Variation { get; init; } = 0.6f;
    [Description("Deviation of a gap's place as the camera is handled")][Range(0d, 1d)] public UnitsNet.Length Drift { get; init; } = FromMillimeters(2.6);
    [Description("Changes of that place and of the light each second")][Range(0d, 1000d)] public float Pace { get; init; } = 1f;
    [Description("Deviation of the light from frame to frame in stops")][Range(0d, 8d)] public float Flicker { get; init; } = 0.4f;
    [Description("Frames in one turn of the roll, after which fog on the strip comes back. 0 for fog that falls once")][Range(0d, 1e5d)] public float Interval { get; init; }
    [Description("Gaps")] public byte Openings { get; init; } = 3;
    public int Seed { get; init; }

    internal Fin<FilmLeak> Admitted()
        => from leak in FilmLimits.Admitted(this)
           from color in Fault.Unless(Vector3.GreaterThanOrEqualAll(Color, Vector3.Zero), ImagingReason.Range, Color)
           select leak;
}

// --- [WEAR]

[SmartEnum<string>]
public sealed partial class FilmMarkShape {
    public static readonly FilmMarkShape Stroke = new(nameof(Stroke));
    public static readonly FilmMarkShape Particle = new(nameof(Particle));
    public static readonly FilmMarkShape Fiber = new(nameof(Fiber));
    public static readonly FilmMarkShape Mold = new(nameof(Mold));
    public static readonly FilmMarkShape Water = new(nameof(Water));
    public static readonly FilmMarkShape Path = new(nameof(Path));
}

[SmartEnum<string>]
public sealed partial class FilmPlace {
    [Display(Name = "On the film", Description = "Travels with the film")] public static readonly FilmPlace Strip = new(nameof(Strip));
    [Display(Name = "In the gate", Description = "Stays in place as the film passes")] public static readonly FilmPlace Gate = new(nameof(Gate));
}

public sealed record FilmPoint(
    [property: Description("Place across the film in shares of the size of the path")] float Across,
    [property: Description("Place along the film in the same shares")] float Along,
    [property: Description("Width against the one the marks state")][property: Range(0d, 100d)] float Width = 1f,
    [property: Description("Depth and density against theirs")][property: Range(0d, 1d)] float Pressure = 1f);

public sealed record FilmEvent(
    FilmSpan Span,
    [property: Description("Marks gained over these frames as a share of the usual number, -1 for none left")][property: Range(-1d, 100d)] float Lift);

public sealed record FilmMarks(
    FilmMarkShape Shape,
    [property: Description("Marks on a square centimeter of film, on average. 0 sets one mark by hand")][property: Range(0d, 1e4d)] float Density,
    [property: Description("Median length or diameter, 0 for a stroke that runs through every frame of its span")][property: Range(0d, 10d)] UnitsNet.Length Size) {
    [Description("Width of a stroke, a fiber, a hypha or the rim of a stain")][Range(5e-7d, 5e-2d)] public UnitsNet.Length Width { get; init; } = FromMicrometers(10);
    [Description("Whether the marks travel with the film or sit in the gate")] public FilmPlace Place { get; init; } = FilmPlace.Strip;
    [Description("Frames the marks are there. One set by hand on the film lies on the first of them")] public FilmSpan Span { get; init; } = new();
    [Description("Deviation of the logarithm of size")][Range(0d, 1.5d)] public float SizeSpread { get; init; } = 0.6f;
    [Description("Share of the film left clear between bursts of marks, 0 spreads them evenly")][Range(0d, 0.95d)] public float Gathering { get; init; }
    [Range(1e-4d, 10d)] public UnitsNet.Length Burst { get; init; } = FromMillimeters(9);
    [Description("Direction against the travel of the film")][Range(-double.Pi, double.Pi)] public Angle Angle { get; init; }
    [Range(0d, double.Pi)] public Angle AngleSpread { get; init; } = Angle.FromDegrees(180);
    [Description("Turn from one end to the other")][Range(0d, 12d)] public Angle Curl { get; init; }
    [Description("Deviation of the place: along a stroke, from copy to copy, and from frame to frame in the gate")][Range(0d, 0.1d)] public UnitsNet.Length Wander { get; init; }
    [Description("Changes of place and strength each second as the film runs")][Range(0d, 1e5d)] public float Pace { get; init; }
    [Description("Share of the strength that differs from mark to mark and comes and goes at that pace")][Range(0d, 1d)] public float Variation { get; init; }
    [Description("Depth cut from the surface into the emulsion")][Range(0d, 1e-2d)] public UnitsNet.Length Depth { get; init; }
    [Description("Density of the matter of the mark, or of the walls of a scratch where they turn light away")][Range(0d, 6d)] public float Opacity { get; init; }
    [Description("Loss of that density as a mark grows")][Range(0d, 2d)] public float Thinning { get; init; }
    [Description("Mean distance of the mark from the plane in focus")][Range(0d, 2e-3d)] public UnitsNet.Length Height { get; init; }
    [Description("Density of the shadow the mark casts against its own, or of the line along the edges of a stroke")][Range(0d, 6d)] public float Shadow { get; init; }
    [Description("Share of its density the middle of a fiber lacks, which leaves its outline dark")][Range(0d, 1d)] public float Clearness { get; init; }
    [Description("Share of a stroke's length over which its ends narrow")][Range(0d, 1d)] public float Taper { get; init; }
    [Description("Deviation of an outline as a share of its size")][Range(0d, 1d)] public float Roughness { get; init; }
    [Description("Place of a mark set by hand, from the middle of the film")][Range(-0.1d, 0.1d)] public UnitsNet.Length Across { get; init; }
    [Description("Its place along the film in frames from the middle of the first, -0.5 for the line before it")][Range(-0.5d, 0.5d)] public float Along { get; init; }
    [Description("Frames from one copy of it to the next, 0 for a single mark")][Range(0d, 1e5d)] public float Interval { get; init; }
    [Description("Points of a path a maker drew")] public Seq<FilmPoint> Points { get; init; }
    public int Seed { get; init; }

    public static FilmMarks Dust { get; } = new(FilmMarkShape.Particle, 15f, FromMicrometers(14)) {
        Roughness = 0.23f, SizeSpread = 0.9f, Gathering = 0.3f, Opacity = 1.6f, Thinning = 0.4f, Height = FromMicrometers(14), Shadow = 0.25f,
    };
    public static FilmMarks Lint { get; } = new(FilmMarkShape.Fiber, 0.35f, FromMicrometers(700)) {
        Width = FromMicrometers(9), SizeSpread = 0.6f, Gathering = 0.2f, Curl = Angle.FromRadians(4.5), Opacity = 1.7f, Height = FromMicrometers(28), Shadow = 0.3f, Clearness = 0.5f,
    };
    public static FilmMarks GateHair { get; } = new(FilmMarkShape.Fiber, 0f, FromMillimeters(3.2)) {
        Place = FilmPlace.Gate, Width = FromMicrometers(34), SizeSpread = 0f, Angle = Angle.FromRadians(0.5), AngleSpread = default, Curl = Angle.FromRadians(2.4), Wander = FromMicrometers(6), Pace = 5f,
        Variation = 0.1f, Opacity = 2.2f, Height = FromMicrometers(90), Shadow = 0.1f, Across = FromMillimeters(7.6), Along = 0.44f,
    };
    public static FilmMarks GateDust { get; } = new(FilmMarkShape.Particle, 3f, FromMicrometers(40)) {
        Place = FilmPlace.Gate, SizeSpread = 0.8f, Roughness = 0.23f, Opacity = 2f, Thinning = 0.4f, Height = FromMicrometers(90),
    };
    public static FilmMarks Scratches { get; } = new(FilmMarkShape.Stroke, 0.09f, FromMillimeters(26)) {
        Width = FromMicrometers(11), Taper = 0.2f, SizeSpread = 0.9f, Gathering = 0.6f, Burst = FromMillimeters(60), AngleSpread = Angle.FromRadians(0.012), Curl = Angle.FromRadians(0.02),
        Wander = FromMicrometers(4), Pace = 40f, Variation = 0.95f, Depth = FromMicrometers(6), Opacity = 0.9f,
    };
    public static FilmMarks RunningScratch { get; } = new(FilmMarkShape.Stroke, 0f, default) {
        Span = new(Count: 40), Width = FromMicrometers(14), Taper = 0.05f, SizeSpread = 0f, AngleSpread = default, Wander = FromMicrometers(40), Pace = 3f, Variation = 0.5f, Depth = FromMicrometers(9),
        Opacity = 0.9f, Across = FromMillimeters(2.4),
    };
    public static FilmMarks Abrasion { get; } = new(FilmMarkShape.Stroke, 3.7f, FromMillimeters(1.5)) {
        Width = FromMicrometers(7), Taper = 0.2f, SizeSpread = 0.7f, Gathering = 0.7f, Burst = FromMillimeters(5), Angle = Angle.FromRadians(0.25), AngleSpread = Angle.FromRadians(0.35),
        Curl = Angle.FromRadians(0.25), Wander = FromMicrometers(3), Pace = 260f, Variation = 1f, Depth = FromMicrometers(3), Opacity = 0.7f,
    };
    public static FilmMarks Cinch { get; } = new(FilmMarkShape.Stroke, 6.3f, FromMillimeters(2.6)) {
        Width = FromMicrometers(9), Taper = 0.2f, SizeSpread = 0.45f, Gathering = 0.88f, Burst = FromMillimeters(7), Angle = Angle.FromRadians(0.05), AngleSpread = Angle.FromRadians(0.03),
        Wander = FromMicrometers(3), Pace = 200f, Variation = 0.9f, Depth = FromMicrometers(4), Opacity = 0.7f,
    };
    public static FilmMarks Chips { get; } = new(FilmMarkShape.Particle, 0.5f, FromMicrometers(60)) {
        Roughness = 0.23f, SizeSpread = 0.8f, Gathering = 0.5f, Burst = FromMillimeters(15), Variation = 0.6f, Depth = FromMicrometers(24),
    };
    public static FilmMarks Mold { get; } = new(FilmMarkShape.Mold, 0.15f, FromMillimeters(4.2)) {
        Width = FromMicrometers(13), SizeSpread = 0.5f, Gathering = 0.5f, Burst = FromMillimeters(12), Variation = 0.7f, Depth = FromMicrometers(9), Opacity = 0.18f,
    };
    public static FilmMarks Water { get; } = new(FilmMarkShape.Water, 0.14f, FromMillimeters(4.2)) {
        Width = FromMicrometers(26), Roughness = 0.14f, Gathering = 0.2f, Burst = FromMillimeters(20), AngleSpread = Angle.FromRadians(0.6), Opacity = 0.3f,
    };
    public static FilmMarks Tear { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(18)) {
        Width = FromMillimeters(0.42), SizeSpread = 0f, Taper = 1f, Angle = Angle.FromRadians(1.4), AngleSpread = default, Wander = FromMillimeters(0.6), Pace = 90f, Depth = FromMillimeters(10),
        Shadow = 0.5f, Across = FromMillimeters(9),
    };
    public static FilmMarks Splice { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(200)) {
        Width = FromMillimeters(1.8), SizeSpread = 0f, Angle = Angle.FromDegrees(90), AngleSpread = default, Opacity = 0.25f, Shadow = 0.6f, Along = -0.5f,
    };
    public static FilmMarks Tape { get; } = Splice with { Width = FromMillimeters(19), Opacity = 0.05f, Shadow = 0.35f };
}

public sealed record FilmWear(Seq<FilmMarks> Marks) : IDomains<FilmWear> {
    private const int MostMarks = 64;
    private const int MostEvents = 16;
    private const int MostPoints = 256;

    public static Seq<DomainRule<FilmWear>> Domains { get; } = [
        DomainRule.Of(static (FilmWear state) => state.Amount, static _ => Scale.Percent.Within(0d, 10d) with { Usual = Some((0d, 2d)) }),
        .. DomainRule.Each(static (FilmWear state) => state.Fading, static _ => Scale.Percent, static dye => dye.X, static dye => dye.Y, static dye => dye.Z),
    ];

    public static FilmWear Default { get; } = new([FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion]);
    public static FilmWear Vintage { get; } = Default with { Fading = new(0.28f, 0.06f, 0.14f), Stain = 0.06f, Unevenness = 0.02f };
    public static FilmWear Dusty { get; } = new([FilmMarks.Dust with { Density = 43f }, FilmMarks.Lint with { Density = 2.1f }]);
    public static FilmWear GateHair { get; } = new([FilmMarks.Dust, FilmMarks.GateHair, FilmMarks.GateDust]);
    public static FilmWear Damaged { get; } = new([
        FilmMarks.Dust with { Density = 30f }, FilmMarks.Lint with { Density = 1.4f }, FilmMarks.Scratches with { Density = 0.52f }, FilmMarks.Abrasion, FilmMarks.Cinch,
        FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
    ]) { Fading = new(0.4f, 0.1f, 0.25f), Stain = 0.1f, Unevenness = 0.05f };

    [Description("Scattered marks against the number each kind states")] public float Amount { get; init; } = 1f;
    [Description("Runs of frames on which scattered marks come more or less often")] public Seq<FilmEvent> Events { get; init; }
    [Description("Picture of the share of the scattered marks that stay at each place")] public Option<PixelPass> Guide { get; init; }
    [Description("Share of the cyan, magenta and yellow dye lost with age")] public Vector3 Fading { get; init; }
    [Description("Yellow density that age leaves in the gelatin")][Range(0d, 2d)] public float Stain { get; init; }
    [Description("Deviation of density over the film from uneven development")][Range(0d, 1d)] public float Unevenness { get; init; }
    [Range(1e-4d, 1d)] public UnitsNet.Length UnevennessSize { get; init; } = FromMillimeters(9);
    [Description("Blur of matter above the film for each unit of height, the reciprocal of the f-number")][Range(0d, 1d)] public float Defocus { get; init; } = 0.3f;
    [Description("Travel of a shadow across the film for each unit of height")] public Vector2 Lamp { get; init; } = new(0.6f, 0.4f);
    [Description("Share of a scratch the liquid of a wet gate fills")][Range(0d, 1d)] public float Wetting { get; init; }

    internal Option<FilmWear> OnStrip()
        => Some(this with { Marks = Marks.Filter(static marks => marks.Place == FilmPlace.Strip).Strict() })
            .Filter(static wear => !wear.Marks.IsEmpty || wear.Fading != Vector3.Zero || wear.Stain > 0f || wear.Unevenness > 0f);

    internal Option<FilmWear> InGate()
        => Some(new FilmWear(Marks.Filter(static marks => marks.Place == FilmPlace.Gate).Map(marks => marks with { Density = Amount * marks.Density }).Strict()) { Events = Events, Guide = Guide })
            .Filter(wear => !wear.Marks.IsEmpty && (Amount > 0f || wear.Marks.Exists(static marks => marks.Density is 0f)));

    internal Fin<FilmWear> Admitted()
        => from wear in FilmLimits.Admitted(this)
           from count in Fault.Unless(Marks.Count <= MostMarks && Events.Count <= MostEvents, ImagingReason.Miscounted, (Marks.Count, Events.Count))
           from marks in Marks.Traverse(static held => FilmLimits.Admitted(held)).As()
           from points in Fault.Unless(Marks.ForAll(static held => held.Points.Count <= MostPoints), ImagingReason.Miscounted, Marks.Map(static held => held.Points.Count))
           from events in Events.Traverse(static held => FilmLimits.Admitted(held)).As()
           select wear;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilmLimits {
    internal static Fin<T> Admitted<T>(T state) where T : notnull
        => Property.Derived<T>().Choose(control => control.Number(state).Bind(number => control.Measure(state).Bind(scale => scale.Nearest(number).Refusal))).Head
            .Match<Fin<T>>(Some: error => Fault.Of(ImagingReason.Range, state, inner: error), None: () => state);
}
