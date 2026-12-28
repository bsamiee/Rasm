using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SpotInk(string Name, Print_ink Ink) {
    public static Seq<SpotInk> Standard { get; } = toSeq(typeof(MediaTypes).GetFields(BindingFlags.Public | BindingFlags.Static))
        .Choose(static field => field.GetValue(null) is Print_ink ink
            ? Some(new SpotInk(CultureInfo.InvariantCulture.TextInfo.ToTitleCase(field.Name[(field.Name.IndexOf('_', StringComparison.Ordinal) + 1)..].Replace('_', ' ')), ink))
            : None)
        .Strict();

    internal static Seq<SpotInk> Named(Seq<Print_ink> inks) {
        Seq<SpotInk> named = inks.Map(static ink => Standard.Find(held => held == held with { Ink = ink }).IfNone(() => new SpotInk(nameof(Ink), ink))).Strict();
        return named.Map((held, index) => named.Take(index).Count(earlier => string.Equals(earlier.Name, held.Name, StringComparison.Ordinal)) switch {
            0 => held,
            var repeats => held with { Name = string.Create(CultureInfo.InvariantCulture, $"{held.Name} {repeats + 1}") },
        }).Strict();
    }
}

public sealed record PrintPlate(
    [property: Description("Name of the ink, which the plate and its file carry")] string Name,
    [property: Description("Ink, screen, press unit, source, tones and register of the plate")] Print_plate Settings);

public sealed record PrintDraws(
    [property: Description("Fibers of the sheet")] HashSeed Paper,
    [property: Description("Place where every plate lands")] HashSeed Registration,
    [property: Description("Chance in the screens")] HashSeed Screen,
    [property: Description("Clouds, streaks, starvation, washes and drops of the press")] HashSeed Press) {
    public static PrintDraws Of(int seed)
        => new(new HashSeed(seed, 0u, HashSeed.Named(nameof(Paper))), new HashSeed(seed, 0u, HashSeed.Named(nameof(Registration))),
            new HashSeed(seed, 0u, HashSeed.Named(nameof(Screen))), new HashSeed(seed, 0u, HashSeed.Named(nameof(Press))));

    public PrintDraws After(uint sheets) {
        return new(Moved(Paper), Moved(Registration), Moved(Screen), Moved(Press));

        HashSeed Moved(HashSeed held) => held with { Draw = unchecked(held.Draw + sheets) };
    }
}

public sealed record PrintProcess(
    [property: Description("Plates in print order, first ink lowest")] Seq<PrintPlate> Plates,
    [property: Description("Paper the inks meet")] Paper_stock Stock,
    [property: Description("How the colors of a picture divide among the plates")] Print_separation Separation) {
    private const int MostCharted = 20;

    // --- [PROCESSES]

    public static PrintProcess Offset { get; } = Of(print_process_offset, print_plates_offset);
    public static PrintProcess Newsprint { get; } = Of(print_process_newsprint, print_plates_newsprint);
    public static PrintProcess BlackNewsprint { get; } = Newsprint with { Plates = Newsprint.Plates.Take(1).Strict() };
    public static PrintProcess Risograph { get; } = Of(print_process_risograph, print_plates_risograph);
    public static PrintProcess ScreenPrint { get; } = Of(print_process_screen_print, print_plates_screen_print);
    public static PrintProcess ScreenPrintOnDark { get; } = Of(print_process_screen_print_on_dark, print_plates_screen_print_on_dark);
    public static PrintProcess Letterpress { get; } = Of(print_process_letterpress, print_plates_letterpress);
    public static PrintProcess Engraving { get; } = Of(print_process_engraving, print_plates_engraving);
    public static PrintProcess Mezzotint { get; } = Of(print_process_mezzotint, print_plates_mezzotint);
    public static PrintProcess Linocut { get; } = Of(print_process_linocut, print_plates_linocut);
    public static PrintProcess Woodblock { get; } = Of(print_process_woodblock, print_plates_woodblock);
    public static PrintProcess Thermal { get; } = Of(print_process_thermal, print_plates_thermal);
    public static PrintProcess Photocopy { get; } = Of(print_process_photocopy, print_plates_photocopy);
    public static PrintProcess DotMatrix { get; } = Of(print_process_dot_matrix, print_plates_dot_matrix);

    private static PrintProcess Of(Print_process process, Print_plate[] plates) {
        Seq<Print_plate> held = toSeq(plates);
        return new(SpotInk.Named(held.Map(static plate => plate.ink)).Zip(held, static (ink, plate) => new PrintPlate(ink.Name, plate)).Strict(), process.stock, process.separation);
    }

    [Description("Sheet of the run, for each part that differs from one to the next")]
    public PrintDraws Draws { get; init; } = PrintDraws.Of(0);

    // --- [CHANGES]

    public PrintProcess EachPlate(Func<Print_plate, Print_plate> change) => this with { Plates = Plates.Map(plate => plate with { Settings = change(plate.Settings) }).Strict() };

    public PrintProcess Inked(params Seq<SpotInk> inks)
        => Plates.IsEmpty ? this : this with {
            Plates = inks.Map((ink, index) => new PrintPlate(ink.Name, Plates[index % Plates.Count].Settings with {
                ink = ink.Ink,
                neutral = Plates.Find(plate => string.Equals(plate.Name, ink.Name, StringComparison.Ordinal)).Map(static plate => plate.Settings.neutral).IfNone(0f),
            })).Strict(),
        };

    public PrintProcess Colored(Seq<Unicolour> colors)
        => this with {
            Plates = Plates.Map((plate, index) => colors.At(index).Map(color => plate with {
                Settings = plate.Settings with {
                    ink = new Print_ink {
                        printed = reflectance_white_board, sheet = reflectance_white_board, density = Density(color),
                        scattering = plate.Settings.ink.scattering, solubility = plate.Settings.ink.solubility,
                    },
                },
            }).IfNone(plate)).Strict(),
        };

    public PrintProcess On(Unicolour paper) => this with { Stock = Stock with { reflectance = reflectance_white_board, density = Density(paper) } };

    private static Vector3 Density(Unicolour color)
        => -Vector3.Log(Vector3.Max(ColorMetadata.LinearSrgb.Encoding.Gamut.Linear(color).AsVector3(), new Vector3(1e-3f))) / float.Log(10f);

    // --- [CHARTS]

    [Description("Color of every combination of solids. The bits of a pixel's number, row by row, say which plates print")]
    public Fin<Picture> Chart()
        => from valid in Valid
           from charted in Fault.Unless(Plates.Count <= MostCharted, ImagingReason.Range, Plates.Count)
           from extent in PixelExtent.Validated(1 << ((Plates.Count + 1) / 2), 1 << (Plates.Count / 2))
           select (Picture)new Picture.Generated(extent, new Printing.Overprints(this));

    // --- [LIMITS]

    internal Fin<Unit> Valid
        => from counted in Fault.Unless(Plates.Count is >= 1 and <= (int)Plate_limit.count, ImagingReason.Range, Plates.Count)
           from named in Fault.Unless(Plates.Map(static plate => plate.Name).Distinct().Count == Plates.Count, ImagingReason.Repeated, Plates.Map(static plate => plate.Name))
           select named;
}
