using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using static UnitsNet.Length;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal HashSeed Seeded(uint stream) => new(Seed, 0u, stream);

    internal Seq<FilmWear> Wear => CameraWear.ToSeq() + PrintWear.ToSeq();

    public FilmFrame At(NodaTime.Duration time) => this with { Index = int.CreateSaturating(Index + double.Floor(double.Max(time.TotalSeconds, 0d) * Rate)) };

    internal FilmFrame InStage() => this with { CameraWear = CameraWear.Bind(static wear => wear.OnStrip()), PrintWear = PrintWear.Bind(static wear => wear.OnStrip()), Gate = None };

    internal Fin<FilmFrame> Admitted()
        => from frame in FilmLimits.Admitted(this)
           from grain in Fault.Unless(Vector3.GreaterThanOrEqualAll(Vector3.Min(CameraGrain, PrintGrain), Vector3.Zero), ImagingReason.Range, (CameraGrain, PrintGrain))
           from wear in Wear.Traverse(static held => held.Admitted()).As()
           from gate in Gate.Traverse(static held => FilmLimits.Admitted(held)).As()
           select frame;

    internal Picture Shown(Picture picture, Seq<FilmWear> wear, FilmStock stock, PixelExtent extent, Point origin, uint stream) {
        return Marked(
            Gate.Fold(Marked(picture, static held => held.OnStrip()), (held, gate) => new Picture.Filtered(held, new ImageFilter.FilmGate(gate, this, extent, Seeded(stream)) { Origin = origin })),
            static held => held.InGate());

        Picture Marked(Picture under, Func<FilmWear, Option<FilmWear>> chosen)
            => wear.Choose(chosen).Fold(under, (held, marks) => new Picture.Positional(held, new PositionalOperation.PictureDamage(stock, marks, this, extent, Seeded(stream)) { Origin = origin }));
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
