using System.ComponentModel.DataAnnotations;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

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
