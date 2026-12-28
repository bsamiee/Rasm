using System.ComponentModel;
using System.Numerics;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A material cut by a section, with its fill from each scale upward. Hatch, cut area, legend and a host's own section style all read it")]
public sealed record SectionMaterial {
    private SectionMaterial(string name, Seq<(Option<DrawingScale> Above, HatchFill Fill)> fills, Option<Clause> source = default, Option<string> code = default)
        => (Name, Fills, Source, Code) = (name, fills, source, code);

    public string Name { get; init; }
    public Option<string> Code { get; }
    public Option<Clause> Source { get; }
    public Seq<(Option<DrawingScale> Above, HatchFill Fill)> Fills { get; }

    [MethodShape]
    public static Fin<SectionMaterial> Validated(string name, Seq<(Option<DrawingScale> Above, HatchFill Fill)> fills)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, nameof(Name)),
            Fault.Unless(fills.Tail.ForAll(static row => row.Above.IsSome) && fills.Zip(fills.Tail).ForAll(static pair => pair.First.Above.CompareTo(pair.Second.Above) < 0),
                DraftingReason.Order, name))
            .Apply((_, _) => new SectionMaterial(name.Trim(), fills.Strict())).As();

    public Option<HatchFill> At(DrawingScale scale, LineWidth pen)
        => Fills.Filter(row => row.Above.ForAll(limit => scale > limit) && row.Fill.Legible(scale, pen)).Last.Map(row => row.Fill.At(scale, pen));

    // --- [CUT_AREAS]

    public static Clause CutSource => Publication.Iso128Part50.At("5 to 10");

    [Description("How a cut area is drawn: hatched in a wide outline, unhatched in an extra-wide one, or blackened where the layer is too thin, with the clearance it keeps from another blackened layer")]
    public (Option<HatchFill> Fill, StrokeStyle Outline, UnitsNet.Length Clearance) Poche(StyleMetrics style, Option<UnitsNet.Length> thickness = default) {
        LineWidth pen = style.Lines.Stroke(LineRole.Hatching).Width;
        Option<HatchFill> fill = At(style.Scale, pen);
        return thickness.Exists(layer => style.Scale.ToPaper(layer) < pen.MinimumGap * 2)
            ? (Some<HatchFill>(HatchFill.Tinted.Solid), style.Lines.Stroke(LineRole.Hatching), UnitsNet.Length.FromMillimeters(0.7m))
            : (fill, style.Lines.Stroke(fill.IsSome ? LineRole.HatchedCut : LineRole.Cut), UnitsNet.Length.Zero);
    }

    [Description("The area of a wall or layer cut by the section, from its closed outline in the model and those of the holes in it")]
    public DrawingMarks Cut(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> outline, StyleMetrics style, params Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> holes) {
        Seq<(double Around, double Within)> lines = outline.Cons(holes).Map(HatchFill.Sides).Map(static sides => (
            sides.Sum(static side => Complex.Abs(side.To - side.From)),
            double.Abs(sides.Sum(side => (Complex.Conjugate(side.From - sides[0].From) * (side.To - sides[0].From)).Imaginary)) / 2d)).Strict();
        double half = lines.Sum(static line => line.Around) / 2d;
        double area = lines[0].Within - lines.Tail.Sum(static line => line.Within);
        double discriminant = half * half - 4d * area;
        UnitsNet.Length thickness = UnitsNet.Length.FromMillimeters(discriminant > 0d ? 2d * area / (half + double.Sqrt(discriminant)) : half / 2d);
        (Option<HatchFill> fill, StrokeStyle edge, _) = Poche(style, thickness);
        return Filled(fill, edge, outline.Cons(holes).Map(line => line.Map(at => (style.Scale.ToPaper(at.X), style.Scale.ToPaper(at.Y))).Strict()).Strict(), style) with { Key = [Key(style)] };
    }

    [Description("Name of this material with its sample for a legend, as a cut area states it. Without a fill at the scale it shows the finest")]
    public (string Name, DrawingMarks Sample) Key(StyleMetrics style) {
        (Option<HatchFill> fill, StrokeStyle edge, _) = Poche(style);
        return (Name, Filled(fill || Fills.Last.Map(row => row.Fill.At(style.Scale, style.Lines.Stroke(LineRole.Hatching).Width)), edge, [style.Swatch.Outline], style));
    }

    internal static DrawingMarks Filled(Option<HatchFill> fill, StrokeStyle edge, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> outlines, StyleMetrics style)
        => new(
            outlines.Map(line => (Style: edge, Points: line)) + fill.Filter(static held => held is HatchFill.Spanning).ToSeq().Bind(figure => figure.Lines(outlines))
                .Map(line => (Style: style.Lines.Stroke(LineRole.Hatching), Points: line)),
            Fills: fill.Filter(static held => held is not HatchFill.Spanning).Map(held => (held, outlines)).ToSeq());

    // --- [PATTERNS]

    private static UnitsNet.Length Pens(int count) => LineWidth.Width025.Width * count;

    private static HatchFill.Lined Ruled(int degrees, int repeat, params Seq<(int Offset, Seq<int> Dashes)> lines)
        => HatchFill.Lined.Ruled(Angle.FromDegrees(degrees), Pens(repeat),
            lines.Map(static line => (Pens(line.Offset), line.Dashes.Map(Pens).Strict())).Strict(), LineWidth.Width025);

    private static HatchFill.Lined Motif(int side, params Seq<(int FromX, int FromY, int ToX, int ToY)> lines)
        => new(lines.Map(line => LineFamily.Repeated((Pens(side), Pens(side)), ((Pens(line.FromX), Pens(line.FromY)), (Pens(line.ToX), Pens(line.ToY))))).Strict(),
            Pens(4), pen: LineWidth.Width025);

    private static HatchFill.Lined Stippled(int side, params Seq<(int X, int Y)> dots) => Motif(side, dots.Map(static dot => (dot.X, dot.Y, dot.X, dot.Y)));

    private static SectionMaterial OfNcs(string name, string masterFormat, Option<int> above, HatchFill fill)
        => new(name, [(above.Bind(static model => DrawingScale.FromTerms(1, model).ToOption()), fill)], Publication.Ncs.At($"UDS 6.2, {masterFormat}"), masterFormat);

    private static SectionMaterial OfDin(string code, string name, HatchFill fill) => new(name, [(None, fill)], Publication.DinIso128Part50.At($"Annex NB, {code}"), code);

    // --- [CONCRETE_AND_MASONRY]

    public static readonly SectionMaterial NcsConcrete = OfNcs("concrete, cast in place", "03 30 00", 100, Motif(80,
        (12, 12, 20, 14), (20, 14, 14, 20), (14, 20, 12, 12), (52, 30, 60, 28), (60, 28, 57, 37), (57, 37, 52, 30), (28, 60, 35, 64), (35, 64, 27, 68), (27, 68, 28, 60))
        .Combine(Stippled(80, (4, 4), (30, 8), (62, 10), (74, 20), (40, 22), (22, 34), (5, 40), (76, 40), (36, 46), (18, 50), (66, 50), (48, 54), (58, 64), (70, 66), (10, 70), (44, 72))));
    public static readonly SectionMaterial NcsLightweightConcrete = OfNcs("concrete, lightweight", "03 50 00", 100, Motif(48,
        (8, 8, 13, 9), (13, 9, 9, 13), (9, 13, 8, 8), (32, 28, 37, 27), (37, 27, 35, 32), (35, 32, 32, 28))
        .Combine(Stippled(48, (3, 20), (6, 36), (14, 26), (18, 4), (20, 42), (22, 15), (26, 34), (29, 7), (31, 45), (38, 16), (42, 38), (45, 6), (46, 25))));
    public static readonly SectionMaterial NcsGrout = OfNcs("grout", "04 05 00", 50, Stippled(40, (3, 6), (9, 17), (14, 3), (16, 28), (22, 12), (25, 36), (31, 22), (34, 5), (37, 31), (6, 34)));
    public static readonly SectionMaterial NcsBrick = OfNcs("brick, common/face", "04 21 00", 100, Ruled(45, 10, (0, [])));
    public static readonly SectionMaterial NcsConcreteMasonryUnit = OfNcs("concrete masonry unit", "04 22 00", 100, Ruled(45, 12, (0, [])).Combine(Ruled(135, 12, (0, []))));
    public static readonly SectionMaterial NcsRammedEarth = OfNcs("adobe rammed earth", "04 24 00", 100, Ruled(45, 14, (0, []), (7, [0, -9])));
    public static readonly SectionMaterial NcsAshlarStone = OfNcs("stone, ashlar", "04 40 00", 100, Ruled(45, 14, (0, []), (7, [12, -4])));
    public static readonly SectionMaterial NcsRubbleStone = OfNcs("stone, rubble", "04 40 00", 100, Ruled(45, 18, (0, []), (9, [2, -14])));

    // --- [METAL_AND_WOOD]

    public static readonly SectionMaterial NcsSteel = OfNcs("steel and other metals", "05 05 00", 100, Ruled(45, 20, (0, []), (4, [])));
    public static readonly SectionMaterial NcsBronze = OfNcs("bronze brass", "05 05 00", 50, Ruled(45, 10, (0, [12, -4])));
    public static readonly SectionMaterial NcsSheetMetal = OfNcs("sheet metal and all metals", "05 50 00", None, HatchFill.Tinted.Solid);
    public static readonly SectionMaterial NcsWoodBlocking = OfNcs("wood blocking or shim", "06 10 00", 50, new HatchFill.Spanning([[(0d, 0d), (1d, 1d)]]));
    public static readonly SectionMaterial NcsWoodFraming = OfNcs("wood framing, continuous", "06 10 00", 50, new HatchFill.Spanning([[(0d, 0d), (1d, 1d)], [(0d, 1d), (1d, 0d)]]));

    // --- [INSULATION]

    public static readonly SectionMaterial NcsBlanketInsulation = OfNcs("insulation, loose fill or blanket", "07 21 00", 50, HatchFill.Spanning.Quilt);
    public static readonly SectionMaterial NcsBoardInsulation = OfNcs("insulation, rigid board", "07 21 00", 50, Ruled(0, 5, (0, [])).Combine(Ruled(90, 5, (0, []))));

    // --- [GROUND]

    public static readonly SectionMaterial NcsUndisturbedEarth = OfNcs("earth, undisturbed", "31 20 00", 100, Motif(24,
        (0, 0, 12, 12), (4, 0, 12, 8), (0, 4, 8, 12), (12, 12, 24, 0), (16, 12, 24, 4), (12, 8, 20, 0),
        (12, 12, 24, 24), (16, 12, 24, 20), (12, 16, 20, 24), (0, 24, 12, 12), (4, 24, 12, 16), (0, 20, 8, 12)));
    public static readonly SectionMaterial NcsCompactedFill = OfNcs("earthwork, compacted fill", "31 20 00", 100, Motif(24,
        (2, 0, 2, 12), (6, 0, 6, 12), (10, 0, 10, 12), (12, 2, 24, 2), (12, 6, 24, 6), (12, 10, 24, 10),
        (14, 12, 14, 24), (18, 12, 18, 24), (22, 12, 22, 24), (0, 14, 12, 14), (0, 18, 12, 18), (0, 22, 12, 22)));
    public static readonly SectionMaterial NcsSand = OfNcs("sand", "31 20 00", 100, Stippled(28, (2, 5), (7, 19), (10, 9), (13, 25), (17, 2), (19, 15), (24, 21), (26, 10)));
    public static readonly SectionMaterial NcsAsphalt = OfNcs("asphalt, section", "32 10 00", 100, Ruled(0, 4, (0, [])));

    public static Seq<SectionMaterial> Ncs { get; } = [
        NcsConcrete, NcsLightweightConcrete, NcsGrout, NcsBrick, NcsConcreteMasonryUnit, NcsRammedEarth, NcsAshlarStone, NcsRubbleStone, NcsSteel, NcsBronze, NcsSheetMetal, NcsWoodBlocking,
        NcsWoodFraming, NcsBlanketInsulation, NcsBoardInsulation, NcsUndisturbedEarth, NcsCompactedFill, NcsSand, NcsAsphalt,
    ];

    // --- [GROUPS]

    public static readonly SectionMaterial DinGeneral = OfDin("U", "Schnittfläche, allgemein", Ruled(45, 10, (0, [])));
    public static readonly SectionMaterial DinNatural = OfDin("SN", "Naturstoffe", Ruled(0, 10, (0, [])));
    public static readonly SectionMaterial DinPlastic = OfDin("SP", "Kunststoffe", Ruled(45, 12, (0, [])).Combine(Ruled(135, 12, (0, []))));

    // --- [METAL]

    public static readonly SectionMaterial DinAlloySteel = OfDin("SM1", "Stahl, legiert", Ruled(45, 28, (0, []), (4, [14, -4]), (8, [])));
    public static readonly SectionMaterial DinCastIron = OfDin("SM3", "Gusseisen", Ruled(45, 28, (0, []), (4, []), (8, []), (18, [14, -4])));

    // --- [GROUND]

    public static readonly SectionMaterial DinSand = OfDin("SN5", "Sand", Ruled(0, 12, (0, [14, -4]), (6, [0, -16])));
    public static readonly SectionMaterial DinClay = OfDin("SN7", "Ton", Ruled(0, 16, (0, []), (8, [14, -4])));

    // --- [MASONRY_AND_CONCRETE]

    public static readonly SectionMaterial DinBrick = OfDin("SN41", "Mauerwerk, Ziegel", Ruled(0, 16, (0, []), (4, [])));
    public static readonly SectionMaterial DinEngineeringBrick = OfDin("SN42", "Mauerwerk mit erhöhter Festigkeit", Ruled(0, 20, (0, []), (4, []), (8, [])));
    public static readonly SectionMaterial DinGypsumBoard = OfDin("SN45", "Gipsplatte", Ruled(0, 20, (0, [0, -6]), (5, [0, -6])));
    public static readonly SectionMaterial DinReinforcedConcrete = OfDin("SN46", "Beton, bewehrt", Ruled(45, 16, (0, []), (8, [14, -4])));
    public static readonly SectionMaterial DinPlainConcrete = OfDin("SN47", "Beton, unbewehrt", Ruled(45, 24, (0, []), (8, [14, -4]), (16, [14, -4])));
    public static readonly SectionMaterial DinWatertightConcrete = OfDin("SN50", "Beton, wasserundurchlässig", Ruled(45, 24, (0, []), (8, []), (16, [14, -4])));

    // --- [GLASS_AND_INSULATION]

    public static readonly SectionMaterial DinGlass = OfDin("SN51", "Glas", Motif(32,
        (2, 2, 8, 8), (6, 2, 12, 8), (10, 2, 16, 8), (18, 18, 24, 24), (22, 18, 28, 24), (26, 18, 32, 24)));
    public static readonly SectionMaterial DinInsulation = OfDin("SN55", "Dämmstoff", HatchFill.Spanning.Quilt);

    public static Seq<SectionMaterial> Din { get; } = [
        DinGeneral, DinNatural, DinPlastic, DinAlloySteel, DinCastIron, DinSand, DinClay, DinBrick, DinEngineeringBrick, DinGypsumBoard, DinReinforcedConcrete, DinPlainConcrete,
        DinWatertightConcrete, DinGlass, DinInsulation,
    ];
}
