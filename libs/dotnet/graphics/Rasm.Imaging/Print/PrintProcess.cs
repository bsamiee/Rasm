using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;
using static Rasm.Imaging.Media.PlateTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Printing : ProceduralField {
    public sealed record Stage(PrintedSheet Sheet, PrintStage Wanted) : Printing;

    public sealed record Bits(PrintedSheet Sheet, Plate_setter Setter, Seq<Picture> Labels) : Printing;

    public sealed record Overprints(PrintProcess Process) : Printing;

    public sealed record Captured(Picture Reflectance, Option<Picture> Relief, Vector2 Size, SheetCapture Capture) : Printing;

    public sealed record Form(Seq<BrushStroke> Strokes, Seq<(Structure_source Kind, Picture Picture)> Guides, float Smoothing) : Printing;
}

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
    private const float StepsToARow = 3f;
    private static readonly Seq<(int Run, int Rise)> s_turns = [(3, 0), (3, 1), (2, 2), (1, 3), (0, 3), (-1, 3), (-2, 2), (-3, 1)];

    internal static float Inch { get; } = (float)UnitsNet.Length.FromInches(1m).Meters.ToDouble();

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
                        scattering = plate.Settings.ink.scattering, solubility = plate.Settings.ink.solubility, refusal = plate.Settings.ink.refusal,
                    },
                },
            }).IfNone(plate)).Strict(),
        };

    public PrintProcess On(Unicolour paper) => this with { Stock = Stock with { reflectance = reflectance_white_board, dye = Density(paper) } };

    [Description("Inks laid without a fault of the press on a sheet without tooth, as a clean halftone")]
    public PrintProcess Faultless
        => EachPlate(static plate => plate with {
            ink = plate.ink with { refusal = 0f },
            press = new Print_press { film = plate.press.film, depth = plate.press.depth, land = plate.press.land, roughness = plate.press.roughness, absorbed = plate.press.absorbed, spread = plate.press.spread },
            offset = default,
            turn = 0f,
            stretch = 0f,
        }) with { Stock = Stock with { tooth = default, formation = 0f, flecks = default } };

    private static Vector3 Density(Unicolour color)
        => -Vector3.Log(Vector3.Max(Gamut.StandardRgb.Linear(color).AsVector3(), new Vector3(1e-3f))) / float.Log(10f);

    // --- [FORM]

    [Description("Rows of every screen along the form of what is drawn. Plates of one ruling share their rows and so begin and end them together. The leading plate runs along the form, and each other plate keeps its angle to it as nearly as whole steps of those rows allow, so the rosette holds where they bend")]
    public PrintProcess AlongForm(int lead = 0) {
        HashMap<float, uint> fields = toHashMap(Plates.Map(static plate => plate.Settings.screen).Filter(Straight).Map(static screen => screen.ruling).Distinct()
            .Map(static (ruling, index) => (ruling, uint.Min((uint)index, (uint)Screen_tile.fields - 1u))));
        float angle = Plates.Skip(lead).Map(static plate => plate.Settings.screen).Find(Straight).Map(static screen => screen.angle).IfNone(0f);
        return EachPlate(plate => plate with { screen = Straight(plate.screen) ? Followed(plate.screen) : plate.screen });

        static bool Straight(Print_screen screen) => screen is { layout: not Screen_layout.form, ruling: > 0f };

        Print_screen Followed(Print_screen screen) {
            (int run, int rise) = s_turns.MinBy(turn => float.Abs(float.Ieee754Remainder(screen.angle - angle - float.Atan2(turn.Rise, turn.Run), float.Pi)));
            return screen with {
                layout = Screen_layout.form,
                field = fields[screen.ruling],
                angle = 0f,
                run = run,
                rise = rise,
                ruling = screen.ruling * float.Hypot(run, rise) / StepsToARow,
            };
        }
    }

    [Description("Distance in meters between the closest rows that follow a form, none where every row is straight")]
    internal Option<float> FormPitch
        => Plates.Map(static plate => plate.Settings.screen).Filter(static screen => screen is { layout: Screen_layout.form, ruling: > 0f })
            .Map(static screen => screen.lattice.aspect * float.Max(float.Hypot(screen.run, screen.rise), 1f) * Inch / screen.ruling)
            .Fold(Option<float>.None, static (closest, pitch) => Some(closest.Map(held => float.Min(held, pitch)).IfNone(pitch)));

    // --- [WINDOWS]

    [Description("Farthest in meters that the ink of one place is decided by another, for a picture whose corners lie this far from the middle of the sheet")]
    internal float Reach(float farthest) {
        const float Deviations = 4f;
        return Separation.trap + Deviations * Stock.spread + Plates.Map(static plate => plate.Settings).Map(plate =>
            plate.offset.Length() + Deviations * plate.press.misregistration + (float.Abs(plate.turn) + Deviations * plate.press.skew + float.Abs(plate.stretch)) * farthest
                + plate.press.slur.Length() + float.Max(plate.press.spread, 0f) + float.Abs(plate.growth)
                + float.Max(plate.press.ghost > 0f ? plate.press.ghost_offset.Length() : 0f, plate.press.feed.lift > 0f ? plate.press.feed.circumference : 0f)).Max(0f);
    }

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
