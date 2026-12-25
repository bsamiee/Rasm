using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Rasm.Imaging.Tone;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class FilmStock {
    public static readonly FilmStock Vision3Tungsten500 = new("vision3-500t");
    public static readonly FilmStock Vision3Daylight250 = new("vision3-250d");
    public static readonly FilmStock Ektachrome100 = new("ektachrome-100d");
    public static readonly FilmStock Portra400 = new("portra-400");
    public static readonly FilmStock Ektar100 = new("ektar-100");
    public static readonly FilmStock TriX400 = new("tri-x-400");
    public static readonly FilmStock Vision2383 = new("vision-2383");
}

public sealed record FilmDevelopment(
    [property: Description("Stops of longer development, shorter below 0")][property: Range(-2f, 4f)] float Push = 0f,
    [property: Description("Silver left beside the dye when the bleach is skipped")][property: Range(0f, 1f)] float RetainedSilver = 0f,
    [property: Description("Separation of colors by inhibitors between layers against the published stock")][property: Range(0f, 3f)] float Inhibition = 1f) {
    public static FilmDevelopment Normal { get; } = new();
}

public sealed record FilmProcess(
    [property: Description("Stock in the camera")] FilmStock Camera,
    [property: Description("Stock the camera film is printed on. Omit to look through the camera film")] Option<FilmStock> Print) {
    public static FilmProcess Default { get; } = new(FilmStock.Vision3Daylight250, FilmStock.Vision2383);
    public static FilmProcess Nostalgia { get; } = new(FilmStock.Portra400, FilmStock.Vision2383) { Exposure = 0.7f };
    public static FilmProcess Silver { get; } = new(FilmStock.TriX400, FilmStock.Vision2383);
    public static FilmProcess Slide { get; } = new(FilmStock.Ektachrome100, None);
    public static FilmProcess Tungsten { get; } = new(FilmStock.Vision3Tungsten500, FilmStock.Vision2383);
    public static FilmProcess RemovedBacking { get; } = Tungsten with { Backing = 0f };
    public static FilmProcess BleachBypass { get; } = Tungsten with { Positive = FilmDevelopment.Normal with { RetainedSilver = 1f } };

    [Description("Stops of exposure over the metered one")][Range(-8f, 8f)] public float Exposure { get; init; }
    [Description("Light of the scene. Omit for the light the stock is balanced for")] public Option<Temperature> Illuminant { get; init; }
    [Description("Even light given to the camera film as a share of middle gray")][Range(0f, 1f)] public float Flash { get; init; }
    [Description("Antihalation backing against the published stock, 0 once it is removed")][Range(0f, 4f)] public float Backing { get; init; } = 1f;
    public FilmDevelopment Negative { get; init; } = FilmDevelopment.Normal;
    public FilmDevelopment Positive { get; init; } = FilmDevelopment.Normal;
    [Description("Red, green and blue printer lights over the timed ones, 12 points to a stop")] public Vector3 PrinterPoints { get; init; }
    [Description("Share of the exposure and color error of a gray card that the printer corrects")][Range(0f, 1f)] public float Timing { get; init; } = 1f;
    [Description("Share of the drift from gray between shadows and highlights that is corrected")][Range(0f, 1f)] public float Tracking { get; init; } = 0.8f;
    [Description("Light of the projector")] public Temperature Lamp { get; init; } = Temperature.FromKelvins(5400);
    [Description("Share of the lamp's color the eye takes for white")][Range(0f, 1f)] public float Adaptation { get; init; } = 1f;
    [Description("Stops of light over the one that shows clear film as white")][Range(-4f, 4f)] public float Projection { get; init; }
    [Description("Stray light on the screen as a share of white")][Range(0f, 0.1f)] public float Flare { get; init; } = 0.002f;
    [Description("Deviation of the spot the projector or scanner lens draws on the film")] public Length Lens { get; init; } = Length.FromMicrometers(4.5);

    public static PixelExtent TableExtent { get; } = PixelExtent.Validated(1024, 68).ThrowIfFail();

    internal Fin<PixelPass> Table
        => Fault.Unless(
            float.IsFinite(Exposure) && Illuminant.ForAll(static light => light.Kelvins is >= 2000 and <= 25000) && Flash is >= 0f and <= 1f && Backing is >= 0f and <= 4f
            && Seq(Negative, Positive).ForAll(static bath => bath.Push is >= -2f and <= 4f && bath.RetainedSilver is >= 0f and <= 1f && bath.Inhibition is >= 0f and <= 3f)
            && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(PrinterPoints)) && Timing is >= 0f and <= 1f && Tracking is >= 0f and <= 1f && Lamp.Kelvins is >= 2000 and <= 25000
            && Adaptation is >= 0f and <= 1f && float.IsFinite(Projection) && Flare is >= 0f and <= 1f && Lens.Micrometers is >= 0 and <= 1000,
            ImagingReason.Range, this).Map(PixelPass (_) => new PixelPass.Generated(TableExtent, new ProceduralField.FilmTable(this)));

    [Description("Primaries of the picture")] public Gamut Working { get; init; } = Gamut.StandardRgb;

    public Fin<ViewTransform> Developed()
        => Table.Map(table => new ViewTransform(ColorMetadata.LinearSrgb.Encoding, [new ColorTransform.Film(table)], ColorMetadata.LinearSrgb.Encoding));

    public Fin<PixelPass> Developed(PixelPass input, FilmFrame frame, Gamut working)
        => from table in (this with { Working = working }).Table
           from stated in frame.Valid
           select (PixelPass)new PixelPass.Filtered(input, new ImageFilter.Film(table, frame, Print.IsSome));
}

public sealed record FilmFrame(
    [property: Description("Width of the picture on the film")] Length Width,
    [property: Description("Travel of the film from frame to frame")] Length Pitch) {
    public static FilmFrame Still35 { get; } = new(Length.FromMillimeters(36), Length.FromMillimeters(38));
    public static FilmFrame Cinema35 { get; } = new(Length.FromMillimeters(24.89), Length.FromMillimeters(19));
    public static FilmFrame Super16 { get; } = new(Length.FromMillimeters(12.52), Length.FromMillimeters(7.62));
    public static FilmFrame Super8 { get; } = new(Length.FromMillimeters(5.79), Length.FromMillimeters(4.23));
    public static FilmFrame Medium645 { get; } = new(Length.FromMillimeters(56), Length.FromMillimeters(45));

    [Description("Grain of the fast, medium and slow crystals of the camera film against a diffuse densitometer, about 1.5 under a scanner lamp")]
    public Vector3 CameraGrain { get; init; } = Vector3.One;
    [Description("Grain of the fast, medium and slow crystals of the print")] public Vector3 PrintGrain { get; init; } = Vector3.One;
    [Description("Stops this frame is exposed over the others")][Range(-4f, 4f)] public float Flicker { get; init; }
    public Option<FilmWear> CameraWear { get; init; }
    [Description("Wear of the film in the projector")] public Option<FilmWear> PrintWear { get; init; }
    public Option<FilmGate> Gate { get; init; }
    [Description("Number of the frame on the strip")][Range(0, int.MaxValue)] public int Index { get; init; }
    public int Seed { get; init; }

    internal Fin<Unit> Valid
        => Fault.Unless(
            Width.Millimeters is > 0 and <= 300 && Pitch.Millimeters is >= 1 and <= 300 && Index >= 0 && float.IsFinite(Flicker)
            && Seq(CameraGrain, PrintGrain).ForAll(static amount => Vector3.GreaterThanOrEqualAll(amount, Vector3.Zero) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(amount)))
            && (CameraWear.ToSeq() + PrintWear.ToSeq()).ForAll(static wear => wear.IsValid), ImagingReason.Range, this).Map(static _ => unit);
}

[SmartEnum<string>]
public sealed partial class FilmMarkShape {
    public static readonly FilmMarkShape Stroke = new("stroke");
    public static readonly FilmMarkShape Particle = new("particle");
    public static readonly FilmMarkShape Fiber = new("fiber");
    public static readonly FilmMarkShape Mold = new("mold");
    public static readonly FilmMarkShape Water = new("water");
}

public sealed record FilmPlace(int Frame, [property: Description("From the middle of the frame across the film")] Length Across, [property: Description("From the middle along the film")] Length Along);

public sealed record FilmMarks(
    FilmMarkShape Shape,
    [property: Description("Marks on a square centimeter of film")] float Density,
    [property: Description("Median length or diameter")] Length Size,
    [property: Description("Width of a stroke, a fiber, a hypha or the rim of a stain")] Length Thickness) {
    [Description("Deviation of the logarithm of size")][Range(0f, 1.5f)] public float SizeSpread { get; init; } = 0.6f;
    [Description("Share of the film between bursts of marks, 0 spreads them evenly")][Range(0f, 1f)] public float Gathering { get; init; }
    public Length Burst { get; init; } = Length.FromMillimeters(9);
    [Description("Direction against the travel of the film")] public Angle Direction { get; init; }
    public Angle DirectionSpread { get; init; } = Angle.FromDegrees(180);
    [Description("Turn from one end to the other")] public Angle Curl { get; init; }
    [Description("Depth cut from the surface into the emulsion")] public Length Depth { get; init; }
    [Description("Share of the depth that varies")][Range(0f, 1f)] public float DepthSpread { get; init; }
    [Description("Density of the matter of the mark")][Range(0f, 6f)] public float Opacity { get; init; }
    [Description("Distance of the mark from the plane in focus")] public Length Height { get; init; }
    [Description("Density of the shadow the mark casts, against its own")][Range(0f, 1f)] public float Shadow { get; init; }
    [Description("Share of a stroke's length over which its ends narrow")][Range(0f, 1f)] public float Taper { get; init; }
    [Description("Wander of an edge against its size")][Range(0f, 1f)] public float Roughness { get; init; }
    [Description("Marks sit in the gate and hold still while the film passes")] public bool InGate { get; init; }
    [Description("Place of a single mark on one frame. Omit to scatter marks by their density")] public Option<FilmPlace> Single { get; init; }
    public int Seed { get; init; }

    public static FilmMarks Dust { get; } = new(FilmMarkShape.Particle, 9f, Length.FromMicrometers(26), Length.FromMicrometers(8)) {
        Roughness = 0.75f, SizeSpread = 0.75f, Gathering = 0.3f, Opacity = 1.6f, Height = Length.FromMicrometers(14), Shadow = 0.25f,
    };
    public static FilmMarks Lint { get; } = new(FilmMarkShape.Fiber, 0.7f, Length.FromMicrometers(420), Length.FromMicrometers(11)) {
        SizeSpread = 0.7f, Gathering = 0.2f, Curl = Angle.FromRadians(3), Opacity = 1.1f, Height = Length.FromMicrometers(28), Shadow = 0.3f,
    };
    public static FilmMarks GateHair { get; } = new(FilmMarkShape.Fiber, 0.12f, Length.FromMillimeters(3.2), Length.FromMicrometers(34)) {
        SizeSpread = 0.5f, Curl = Angle.FromRadians(2.4), Opacity = 2.2f, Height = Length.FromMicrometers(90), Shadow = 0.1f, InGate = true,
    };
    public static FilmMarks Scratches { get; } = new(FilmMarkShape.Stroke, 0.25f, Length.FromMillimeters(26), Length.FromMicrometers(11)) {
        Taper = 0.2f, SizeSpread = 0.9f, Gathering = 0.6f, Burst = Length.FromMillimeters(60), DirectionSpread = Angle.FromRadians(0.012), Curl = Angle.FromRadians(0.02),
        Depth = Length.FromMicrometers(17), DepthSpread = 0.95f,
    };
    public static FilmMarks Abrasion { get; } = new(FilmMarkShape.Stroke, 14f, Length.FromMillimeters(1.5), Length.FromMicrometers(7)) {
        Taper = 0.2f, SizeSpread = 0.7f, Gathering = 0.7f, Burst = Length.FromMillimeters(5), Direction = Angle.FromRadians(0.25), DirectionSpread = Angle.FromRadians(0.35),
        Curl = Angle.FromRadians(0.25), Depth = Length.FromMicrometers(13), DepthSpread = 1f,
    };
    public static FilmMarks Cinch { get; } = new(FilmMarkShape.Stroke, 60f, Length.FromMillimeters(2.6), Length.FromMicrometers(9)) {
        Taper = 0.2f, SizeSpread = 0.45f, Gathering = 0.88f, Burst = Length.FromMillimeters(7), Direction = Angle.FromRadians(0.05), DirectionSpread = Angle.FromRadians(0.03),
        Depth = Length.FromMicrometers(13), DepthSpread = 0.9f,
    };
    public static FilmMarks Chips { get; } = new(FilmMarkShape.Particle, 1.2f, Length.FromMicrometers(60), Length.FromMicrometers(10)) {
        Roughness = 0.75f, SizeSpread = 0.8f, Gathering = 0.5f, Burst = Length.FromMillimeters(15), Depth = Length.FromMicrometers(24), DepthSpread = 0.6f,
    };
    public static FilmMarks Mold { get; } = new(FilmMarkShape.Mold, 0.35f, Length.FromMillimeters(4.2), Length.FromMicrometers(13)) {
        SizeSpread = 0.5f, Gathering = 0.5f, Burst = Length.FromMillimeters(12), Depth = Length.FromMicrometers(9), DepthSpread = 0.7f, Opacity = 0.18f,
    };
    public static FilmMarks Water { get; } = new(FilmMarkShape.Water, 0.2f, Length.FromMillimeters(4.2), Length.FromMicrometers(26)) {
        Roughness = 0.45f, SizeSpread = 0.6f, Gathering = 0.2f, Burst = Length.FromMillimeters(20), DirectionSpread = Angle.FromRadians(0.6), Opacity = 0.3f,
    };

    public static FilmMarks Tear { get; } = new(FilmMarkShape.Stroke, 0f, Length.FromMillimeters(18), Length.FromMillimeters(0.42)) {
        SizeSpread = 0f, Taper = 1f, Roughness = 0.12f, Direction = Angle.FromRadians(1.4), DirectionSpread = Angle.Zero, Depth = Length.FromMillimeters(10), Shadow = 0.5f,
        Single = new FilmPlace(0, Length.FromMillimeters(9), Length.Zero),
    };
    public static FilmMarks Splice { get; } = new(FilmMarkShape.Stroke, 0f, Length.FromMillimeters(100), Length.FromMillimeters(0.9)) {
        SizeSpread = 0f, Direction = Angle.FromDegrees(90), DirectionSpread = Angle.Zero, Opacity = 0.25f, Single = new FilmPlace(0, Length.Zero, Length.Zero),
    };
    public static FilmMarks Tape { get; } = Splice with { Thickness = Length.FromMillimeters(7), Opacity = 0.08f };

    internal bool IsValid
        => float.IsFinite(Density) && Density >= 0f && Size.Micrometers is >= 1 and <= 1e7 && Thickness.Micrometers is >= 0.5 and <= 5e4 && SizeSpread is >= 0f and <= 1.5f
            && Gathering is >= 0f and <= 1f && Burst.Micrometers is >= 100 and <= 1e7 && double.IsFinite(Direction.Radians) && DirectionSpread.Radians is >= 0 and <= double.Pi
            && Curl.Radians is >= 0 and <= 12 && Depth.Micrometers is >= 0 and <= 1e4 && Taper is >= 0f and <= 1f && Roughness is >= 0f and <= 1f && DepthSpread is >= 0f and <= 1f && Opacity is >= 0f and <= 6f
            && Height.Micrometers is >= 0 and <= 2000 && Shadow is >= 0f and <= 1f;
}

public sealed record FilmWear(Seq<FilmMarks> Marks) {
    [Description("Share of the cyan, magenta and yellow dye lost with age")] public Vector3 Fading { get; init; }
    [Description("Deviation of density over the film from uneven development")][Range(0f, 1f)] public float Unevenness { get; init; }
    public Length UnevennessSize { get; init; } = Length.FromMillimeters(9);
    [Description("Blur of matter above the film for each unit of height, the reciprocal of the f-number")][Range(0f, 1f)] public float Defocus { get; init; } = 0.3f;
    [Description("Travel of a shadow across the film for each unit of height")] public Vector2 Lamp { get; init; } = new(0.6f, 0.4f);
    [Description("Marks against the ones stated")][Range(0f, 10f)] public float Amount { get; init; } = 1f;

    public static FilmWear Vintage { get; } = new([FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion]) { Fading = new(0.28f, 0.06f, 0.14f), Unevenness = 0.02f };
    public static FilmWear Dusty { get; } = new([FilmMarks.Dust with { Density = 25f }, FilmMarks.Lint with { Density = 3f }]);
    public static FilmWear Damaged { get; } = new([
        FilmMarks.Dust with { Density = 20f }, FilmMarks.Lint with { Density = 2f }, FilmMarks.Scratches with { Density = 1.5f }, FilmMarks.Abrasion, FilmMarks.Cinch,
        FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
    ]) { Fading = new(0.4f, 0.1f, 0.25f), Unevenness = 0.05f };

    internal bool IsValid
        => Marks.Count <= 12 && Amount is >= 0f and <= 10f && Marks.ForAll(static marks => marks.IsValid) && Vector3.GreaterThanOrEqualAll(Fading, Vector3.Zero) && Vector3.LessThanOrEqualAll(Fading, Vector3.One)
            && Unevenness is >= 0f and <= 1f && UnevennessSize.Micrometers >= 100 && Defocus is >= 0f and <= 1f && float.IsFinite(Lamp.X + Lamp.Y);
}

public sealed record FilmGate(
    [property: Description("Deviation of the picture across the film")] Length Across,
    [property: Description("Deviation of the picture along the film")] Length Along) {
    public static FilmGate Default { get; } = new(Length.FromMicrometers(6), Length.FromMicrometers(6));

    [Description("Share of the picture the opening shows")][Range(0.5f, 1f)] public float Opening { get; init; } = 1f;
    public Length Corner { get; init; }
    [Description("Blur of the edge of the opening")] public Length Edge { get; init; } = Length.FromMicrometers(25);
    [Description("Changes of the picture's place per second")] public float Rate { get; init; } = 3f;
    [Description("Deviation of the step from frame to frame")] public Length Jump { get; init; } = Length.FromMicrometers(4);
    [Description("Deviation of the film out of the plane in focus")] public Length Breathing { get; init; } = Length.FromMicrometers(20);
    [Description("Blur for each unit out of focus, the reciprocal of the f-number")][Range(0f, 1f)] public float Defocus { get; init; } = 0.25f;
    public Length FocalLength { get; init; } = Length.FromMillimeters(50);
    public float Time { get; init; }
}
