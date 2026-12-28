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
    public static FilmFrame Still35 { get; } = new(FromMillimeters(36), FromMillimeters(38));
    public static FilmFrame Cinema35 { get; } = new(FromMillimeters(24.89), FromMillimeters(19));
    public static FilmFrame Super16 { get; } = new(FromMillimeters(12.52), FromMillimeters(7.62));
    public static FilmFrame Super8 { get; } = new(FromMillimeters(5.79), FromMillimeters(4.23)) { Rate = 18f };
    public static FilmFrame Medium645 { get; } = new(FromMillimeters(56), FromMillimeters(45));

    [Description("Grain of the fast, medium and slow crystals of the camera film against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan")]
    public Vector3 CameraGrain { get; init; } = Vector3.One;
    [Description("Grain of the fast, medium and slow crystals of the print")] public Vector3 PrintGrain { get; init; } = Vector3.One;
    [Description("Swing of the exposure from frame to frame in stops")][Range(0d, 4d)] public float Flicker { get; init; }
    [Description("Wear of the camera film, which prints light where it blocks light")] public Option<FilmWear> CameraWear { get; init; }
    [Description("Wear of the film in the projector")] public Option<FilmWear> PrintWear { get; init; }
    [Description("Gate the picture is shown through. Omit to hold it still and whole")] public Option<FilmGate> Gate { get; init; }
    [Description("Share of the film's own color and tone, 0 keeps the picture's color and takes the texture of the film alone")][Range(0d, 1d)] public float Color { get; init; } = 1f;
    [Description("Frames each second")][Range(1d, 120d)] public float Rate { get; init; } = 24f;
    [Description("Number of the frame on the strip")][Range(0, int.MaxValue)] public int Index { get; init; }
    public int Seed { get; init; }

    internal Seq<FilmWear> Wear => CameraWear.ToSeq() + PrintWear.ToSeq();

    public FilmFrame At(NodaTime.Duration time) => this with { Index = int.CreateSaturating(Index + double.Floor(double.Max(time.TotalSeconds, 0d) * Rate)) };

    internal FilmFrame InStage() => this with { CameraWear = CameraWear.Bind(static wear => wear.OnStrip()), PrintWear = PrintWear.Bind(static wear => wear.OnStrip()), Gate = None };

    internal Fin<FilmFrame> Admitted()
        => from frame in FilmLimits.Admitted(this)
           from grain in Fault.Unless(Vector3.GreaterThanOrEqualAll(Vector3.Min(CameraGrain, PrintGrain), Vector3.Zero), ImagingReason.Range, (CameraGrain, PrintGrain))
           from wear in Wear.Traverse(static held => held.Admitted()).As()
           from gate in Gate.Traverse(static held => FilmLimits.Admitted(held)).As()
           select frame;

    internal PixelPass Shown(PixelPass picture, Seq<FilmWear> wear, FilmStock stock, PixelExtent extent, Point origin) {
        return Marked(
            Gate.Fold(Marked(picture, static held => held.OnStrip()), (held, gate) => new PixelPass.Filtered(held, new ImageFilter.FilmGate(gate, this, extent) { Origin = origin })),
            static held => held.InGate());

        PixelPass Marked(PixelPass under, Func<FilmWear, Option<FilmWear>> chosen)
            => wear.Choose(chosen).Fold(under, (held, marks) => new PixelPass.Positional(held, new PositionalOperation.PictureDamage(stock, marks, this, extent) { Origin = origin }));
    }
}

public sealed record FilmGate(
    [property: Description("Deviation of the picture across the film")][property: Range(0d, 1e-3d)] UnitsNet.Length Across,
    [property: Description("Deviation of the picture along the film")][property: Range(0d, 1e-3d)] UnitsNet.Length Along) {
    public static FilmGate Default { get; } = new(FromMicrometers(6), FromMicrometers(6));

    [Description("Share of the picture the opening shows")][Range(0.5d, 1d)] public float Opening { get; init; } = 1f;
    [Description("Radius of the corners of the opening")][Range(0d, 1e-2d)] public UnitsNet.Length Corner { get; init; }
    [Description("Blur of the edge of the opening")][Range(0d, 1e-3d)] public UnitsNet.Length Edge { get; init; } = FromMicrometers(25);
    [Description("Changes of the picture's place per second")][Range(0d, 60d)] public float Rate { get; init; } = 3f;
    [Description("Deviation of the step from frame to frame")][Range(0d, 5e-3d)] public UnitsNet.Length Jump { get; init; } = FromMicrometers(4);
    [Description("Deviation of the film out of the plane in focus")][Range(0d, 1e-3d)] public UnitsNet.Length Breathing { get; init; } = FromMicrometers(20);
    [Description("Blur for each unit out of focus, the reciprocal of the f-number")][Range(0d, 1d)] public float Defocus { get; init; } = 0.25f;
    [Range(1e-3d, 1d)] public UnitsNet.Length FocalLength { get; init; } = FromMillimeters(50);
}

// --- [WEAR]

[SmartEnum<string>]
public sealed partial class FilmMarkShape {
    public static readonly FilmMarkShape Stroke = new(nameof(Stroke));
    public static readonly FilmMarkShape Particle = new(nameof(Particle));
    public static readonly FilmMarkShape Fiber = new(nameof(Fiber));
    public static readonly FilmMarkShape Mold = new(nameof(Mold));
    public static readonly FilmMarkShape Water = new(nameof(Water));
}

public closed record FilmPlace {
    [Description("Scattered over the film and carried by it")] public sealed record Strip : FilmPlace;
    [Description("Scattered in the gate, still while the film passes")] public sealed record Gate : FilmPlace;
    [Description("One mark on one frame, placed from the middle across and along the film")]
    public sealed record Single([property: Range(0, int.MaxValue)] int Frame = 0, UnitsNet.Length Across = default, UnitsNet.Length Along = default) : FilmPlace;
}

public sealed record FilmMarks(
    FilmMarkShape Shape,
    [property: Description("Marks on a square centimeter of film")][property: Range(0d, 1e4d)] float Density,
    [property: Description("Median length or diameter")][property: Range(1e-6d, 10d)] UnitsNet.Length Size) {
    [Description("Width of a stroke, a fiber, a hypha or the rim of a stain")][Range(5e-7d, 5e-2d)] public UnitsNet.Length Width { get; init; } = FromMicrometers(10);
    public FilmPlace Place { get; init; } = new FilmPlace.Strip();
    [Description("Deviation of the logarithm of size")][Range(0d, 1.5d)] public float SizeSpread { get; init; } = 0.6f;
    [Description("Share of the film between bursts of marks, 0 spreads them evenly")][Range(0d, 1d)] public float Gathering { get; init; }
    [Range(1e-4d, 10d)] public UnitsNet.Length Burst { get; init; } = FromMillimeters(9);
    [Description("Direction against the travel of the film")][Range(-double.Pi, double.Pi)] public Angle Angle { get; init; }
    [Range(0d, double.Pi)] public Angle AngleSpread { get; init; } = Angle.FromDegrees(180);
    [Description("Turn from one end to the other")][Range(0d, 12d)] public Angle Curl { get; init; }
    [Description("Depth cut from the surface into the emulsion")][Range(0d, 1e-2d)] public UnitsNet.Length Depth { get; init; }
    [Description("Share of the depth that varies")][Range(0d, 1d)] public float DepthSpread { get; init; }
    [Description("Density of the matter of the mark")][Range(0d, 6d)] public float Opacity { get; init; }
    [Description("Distance of the mark from the plane in focus")][Range(0d, 2e-3d)] public UnitsNet.Length Height { get; init; }
    [Description("Density of the shadow the mark casts, against its own")][Range(0d, 1d)] public float Shadow { get; init; }
    [Description("Share of a stroke's length over which its ends narrow")][Range(0d, 1d)] public float Taper { get; init; }
    [Description("Wander of an edge against its size")][Range(0d, 1d)] public float Roughness { get; init; }
    public int Seed { get; init; }

    internal double Crowd {
        get {
            const double Largest = 2.5d;
            double turned = Shape == FilmMarkShape.Stroke ? double.Sin(double.Min(double.Abs(Angle.Radians) + Largest * AngleSpread.Radians + 0.5d * Curl.Radians, double.Pi / 2d)) : 1d;
            double longest = Size.Centimeters * double.Exp(Largest * SizeSpread);
            double around = 4d * Width.Centimeters;
            return Density * (longest * turned + around) * (longest + around);
        }
    }

    public static FilmMarks Dust { get; } = new(FilmMarkShape.Particle, 25f, FromMicrometers(14)) {
        Roughness = 0.75f, SizeSpread = 0.9f, Gathering = 0.3f, Opacity = 1.6f, Height = FromMicrometers(14), Shadow = 0.25f,
    };
    public static FilmMarks Lint { get; } = new(FilmMarkShape.Fiber, 0.5f, FromMicrometers(700)) {
        Width = FromMicrometers(9), SizeSpread = 0.6f, Gathering = 0.2f, Curl = Angle.FromRadians(4.5), Opacity = 1.7f, Height = FromMicrometers(28), Shadow = 0.3f,
    };
    public static FilmMarks GateHair { get; } = new(FilmMarkShape.Fiber, 0.12f, FromMillimeters(3.2)) {
        Place = new FilmPlace.Gate(), Width = FromMicrometers(34), SizeSpread = 0.5f, Curl = Angle.FromRadians(2.4), Opacity = 2.2f, Height = FromMicrometers(90), Shadow = 0.1f,
    };
    public static FilmMarks Scratches { get; } = new(FilmMarkShape.Stroke, 0.25f, FromMillimeters(26)) {
        Width = FromMicrometers(11), Taper = 0.2f, SizeSpread = 0.9f, Gathering = 0.6f, Burst = FromMillimeters(60), AngleSpread = Angle.FromRadians(0.012), Curl = Angle.FromRadians(0.02),
        Depth = FromMicrometers(6), DepthSpread = 0.95f, Opacity = 0.2f,
    };
    public static FilmMarks Abrasion { get; } = new(FilmMarkShape.Stroke, 14f, FromMillimeters(1.5)) {
        Width = FromMicrometers(7), Taper = 0.2f, SizeSpread = 0.7f, Gathering = 0.7f, Burst = FromMillimeters(5), Angle = Angle.FromRadians(0.25), AngleSpread = Angle.FromRadians(0.35),
        Curl = Angle.FromRadians(0.25), Depth = FromMicrometers(3), DepthSpread = 1f, Opacity = 0.12f,
    };
    public static FilmMarks Cinch { get; } = new(FilmMarkShape.Stroke, 60f, FromMillimeters(2.6)) {
        Width = FromMicrometers(9), Taper = 0.2f, SizeSpread = 0.45f, Gathering = 0.88f, Burst = FromMillimeters(7), Angle = Angle.FromRadians(0.05), AngleSpread = Angle.FromRadians(0.03),
        Depth = FromMicrometers(4), DepthSpread = 0.9f, Opacity = 0.12f,
    };
    public static FilmMarks Chips { get; } = new(FilmMarkShape.Particle, 1.2f, FromMicrometers(60)) {
        Roughness = 0.75f, SizeSpread = 0.8f, Gathering = 0.5f, Burst = FromMillimeters(15), Depth = FromMicrometers(24), DepthSpread = 0.6f,
    };
    public static FilmMarks Mold { get; } = new(FilmMarkShape.Mold, 0.35f, FromMillimeters(4.2)) {
        Width = FromMicrometers(13), SizeSpread = 0.5f, Gathering = 0.5f, Burst = FromMillimeters(12), Depth = FromMicrometers(9), DepthSpread = 0.7f, Opacity = 0.18f,
    };
    public static FilmMarks Water { get; } = new(FilmMarkShape.Water, 0.2f, FromMillimeters(4.2)) {
        Width = FromMicrometers(26), Roughness = 0.45f, Gathering = 0.2f, Burst = FromMillimeters(20), AngleSpread = Angle.FromRadians(0.6), Opacity = 0.3f,
    };
    public static FilmMarks Tear { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(18)) {
        Place = new FilmPlace.Single(Across: FromMillimeters(9)), Width = FromMillimeters(0.42), SizeSpread = 0f, Taper = 1f, Roughness = 0.12f, Angle = Angle.FromRadians(1.4),
        AngleSpread = default, Depth = FromMillimeters(10), Shadow = 0.5f,
    };
    public static FilmMarks Splice { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(100)) {
        Place = new FilmPlace.Single(), Width = FromMillimeters(0.9), SizeSpread = 0f, Angle = Angle.FromDegrees(90), AngleSpread = default, Opacity = 0.25f,
    };
    public static FilmMarks Tape { get; } = Splice with { Width = FromMillimeters(7), Opacity = 0.08f };
}

public sealed record FilmWear(Seq<FilmMarks> Marks) : IDomains<FilmWear> {
    private const int Most = 12;
    private const double Crowded = 128d;

    public static Seq<DomainRule<FilmWear>> Domains { get; } = [
        DomainRule.Of(static (FilmWear state) => state.Amount, static _ => Scale.Percent.Within(0d, 10d) with { Usual = Some((0d, 2d)) }),
        .. DomainRule.Each(static (FilmWear state) => state.Fading, static _ => Scale.Percent, static dye => dye.X, static dye => dye.Y, static dye => dye.Z),
    ];

    public static FilmWear Default { get; } = new([FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion]);
    public static FilmWear Vintage { get; } = Default with { Fading = new(0.28f, 0.06f, 0.14f), Unevenness = 0.02f };
    public static FilmWear Dusty { get; } = new([FilmMarks.Dust with { Density = 70f }, FilmMarks.Lint with { Density = 3f }]);
    public static FilmWear GateHair { get; } = new([FilmMarks.Dust, FilmMarks.GateHair with { Density = 0.6f }]);
    public static FilmWear Damaged { get; } = new([
        FilmMarks.Dust with { Density = 50f }, FilmMarks.Lint with { Density = 2f }, FilmMarks.Scratches with { Density = 1.5f }, FilmMarks.Abrasion, FilmMarks.Cinch,
        FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
    ]) { Fading = new(0.4f, 0.1f, 0.25f), Unevenness = 0.05f };

    [Description("Marks against the ones stated")] public float Amount { get; init; } = 1f;
    [Description("Share of the cyan, magenta and yellow dye lost with age")] public Vector3 Fading { get; init; }
    [Description("Deviation of density over the film from uneven development")][Range(0d, 1d)] public float Unevenness { get; init; }
    [Range(1e-4d, 1d)] public UnitsNet.Length UnevennessSize { get; init; } = FromMillimeters(9);
    [Description("Blur of matter above the film for each unit of height, the reciprocal of the f-number")][Range(0d, 1d)] public float Defocus { get; init; } = 0.3f;
    [Description("Travel of a shadow across the film for each unit of height")] public Vector2 Lamp { get; init; } = new(0.6f, 0.4f);

    internal Option<FilmWear> OnStrip() => Chosen(static place => place is not FilmPlace.Gate);

    internal Option<FilmWear> InGate() => (this with { Fading = Vector3.Zero, Unevenness = 0f }).Chosen(static place => place is FilmPlace.Gate);

    internal Fin<FilmWear> Admitted()
        => from wear in FilmLimits.Admitted(this)
           from count in Fault.Unless(Marks.Count <= Most, ImagingReason.Miscounted, Marks.Count)
           from marks in Marks.Traverse(static held => FilmLimits.Admitted(held)).As()
           from apart in Fault.Unless(Marks.ForAll(held => held.Crowd * Amount <= Crowded), ImagingReason.Range, Marks.Map(held => held.Crowd * Amount))
           select wear;

    private Option<FilmWear> Chosen(Func<FilmPlace, bool> place)
        => Some(this with { Marks = Amount > 0f ? Marks.Filter(marks => place(marks.Place)).Strict() : [] })
            .Filter(static wear => !wear.Marks.IsEmpty || wear.Fading != Vector3.Zero || wear.Unevenness > 0f);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilmLimits {
    internal static Fin<T> Admitted<T>(T state) where T : notnull
        => Property.Derived<T>().Choose(control => control.Number(state).Bind(number => control.Measure(state).Bind(scale => scale.Nearest(number).Refusal))).Head
            .Match<Fin<T>>(Some: error => Fault.Of(ImagingReason.Range, state, inner: error), None: () => state);
}
