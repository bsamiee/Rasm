using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Wacton.Unicolour;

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
    [property: Description("Ink, screen, register and tones of the plate")] Print_plate Settings);

public sealed record PrintProcess(
    [property: Description("Plates in print order, first ink lowest")] Seq<PrintPlate> Plates,
    [property: Description("Film the press lays, and its faults")] Print_press Press,
    [property: Description("Paper the inks meet")] Paper_stock Stock,
    [property: Description("How the colors of a picture divide among the plates")] Print_separation Separation) {
    [Description("Draw of one sheet from the run")]
    public uint Seed { get; init; }

    public static implicit operator PrintProcess(Print_process preset) {
        Seq<Print_plate> plates = toSeq(((ReadOnlySpan<Print_plate>)preset.plates)[..(int)uint.Min(preset.count, (uint)Print_limit.plates)].ToArray());
        return new(SpotInk.Named(plates.Map(static plate => plate.ink)).Zip(plates, static (ink, plate) => new PrintPlate(ink.Name, plate)).Strict(),
            preset.press, preset.stock, preset.separation) { Seed = preset.seed };
    }

    // --- [CHANGES]

    public PrintProcess Screened(Func<Print_screen, Print_screen> change)
        => this with { Plates = Plates.Map(plate => plate with { Settings = plate.Settings with { screen = change(plate.Settings.screen) } }).Strict() };

    public PrintProcess Inked(params Seq<SpotInk> inks)
        => Plates.IsEmpty ? this : Ordered(inks.Map((ink, index) => new PrintPlate(ink.Name, Plates[index % Plates.Count].Settings with { ink = ink.Ink })));

    public PrintProcess Ordered(Seq<PrintPlate> plates) {
        Seq<PrintPlate> held = plates.Strict();
        Option<string> key = Plates.Map(static (plate, index) => (plate.Name, Index: (uint)index)).Find(row => row.Index == Separation.key).Map(static row => row.Name);
        return this with {
            Plates = held,
            Separation = Separation with {
                key = key.Bind(name => held.Map(static (plate, index) => (plate.Name, Index: (uint)index)).Find(row => string.Equals(row.Name, name, StringComparison.Ordinal)))
                    .Map(static row => row.Index).IfNone(uint.MaxValue),
            },
        };
    }

    public PrintProcess Colored(Seq<Unicolour> colors)
        => this with {
            Plates = Plates.Map((plate, index) => colors.At(index).Map(color => plate with {
                Settings = plate.Settings with {
                    ink = plate.Settings.ink with { printed = MediaTypes.reflectance_white_board, sheet = MediaTypes.reflectance_white_board, density = Density(color) },
                },
            }).IfNone(plate)).Strict(),
        };

    public PrintProcess On(Unicolour paper) => this with { Stock = Stock with { reflectance = MediaTypes.reflectance_white_board, density = Density(paper) } };

    private static Vector3 Density(Unicolour color)
        => -Vector3.Log(Vector3.Max(ColorMetadata.LinearSrgb.Encoding.Gamut.Linear(color).AsVector3(), new Vector3(1e-3f))) / float.Log(10f);

    // --- [LIMITS]

    internal Fin<Unit> Valid
        => from counted in Fault.Unless(Plates.Count is >= 1 and <= (int)Print_limit.plates, ImagingReason.Range, Plates.Count)
           from named in Fault.Unless(Plates.Map(static plate => plate.Name).Distinct().Count == Plates.Count, ImagingReason.Repeated, Plates.Map(static plate => plate.Name))
           select named;
}
