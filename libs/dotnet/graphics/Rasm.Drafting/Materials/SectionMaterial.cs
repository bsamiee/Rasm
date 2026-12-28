using System.Diagnostics.CodeAnalysis;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Poche(Option<HatchFill> Fill, StrokeStyle Outline, UnitsNet.Length Clearance) {
    public static Clause Source { get; } = Publication.Iso128Part50.At("5 to 10");

    public static Poche Of(SectionMaterial material, UnitsNet.Length thickness, DrawingScale scale, LineGroup lines) {
        LineWidth pen = lines.Stroke(LineRole.Hatching).Width;
        Option<HatchFill> fill = material.At(scale, pen);
        return scale.ToPaper(thickness) < pen.MinimumGap * 2
            ? new(HatchFill.Tinted.Solid, lines.Stroke(LineRole.Hatching), UnitsNet.Length.FromMillimeters(0.7m))
            : new(fill, lines.Stroke(fill.IsSome ? LineRole.HatchedCut : LineRole.Cut), UnitsNet.Length.Zero);
    }
}

public closed partial class SectionMaterial {
    private SectionMaterial(Seq<(Option<DrawingScale> Above, HatchFill Fill)> fills) => Fills = fills;

    public abstract string Name { get; }
    public abstract Option<Clause> Source { get; }
    public Seq<(Option<DrawingScale> Above, HatchFill Fill)> Fills { get; }

    public Option<HatchFill> At(DrawingScale scale, LineWidth pen)
        => Fills.Filter(row => row.Above.ForAll(limit => scale > limit) && row.Fill.Legible(scale, pen)).Last.Map(row => row.Fill.At(scale, pen));

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is SectionMaterial other && (Name, Source, Fills).Equals((other.Name, other.Source, other.Fills));
    public override int GetHashCode() => (Name, Source, Fills).GetHashCode();

    // --- [PATTERNS]

    private static UnitsNet.Length Pens(int count) => LineWidth.Width025.Width * count;

    private static HatchFill.Lined Ruled(int degrees, int repeat, params Seq<(int Offset, Seq<int> Dashes)> lines)
        => HatchFill.Lined.Ruled(Angle.FromDegrees(degrees), Pens(repeat),
            lines.Map(static line => (Pens(line.Offset), line.Dashes.Map(Pens).Strict())).Strict(), LineWidth.Width025);

    private static HatchFill.Lined Motif(int side, params Seq<(int FromX, int FromY, int ToX, int ToY)> lines)
        => new(lines.Map(line => LineFamily.Repeated((Pens(side), Pens(side)), ((Pens(line.FromX), Pens(line.FromY)), (Pens(line.ToX), Pens(line.ToY))))).Strict(),
            Pens(4), pen: LineWidth.Width025);

    private static HatchFill.Lined Stippled(int side, params Seq<(int X, int Y)> dots) => Motif(side, dots.Map(static dot => (dot.X, dot.Y, dot.X, dot.Y)));

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Ncs : SectionMaterial {
        public override string Name => Key;
        public string MasterFormat { get; }
        public override Option<Clause> Source => Publication.Ncs.At($"UDS 6.2, {MasterFormat}");

        // --- [CONCRETE_AND_MASONRY]

        public static readonly Ncs Concrete = new("concrete, cast in place", "03 30 00", General(Motif(80,
            (12, 12, 20, 14), (20, 14, 14, 20), (14, 20, 12, 12), (52, 30, 60, 28), (60, 28, 57, 37), (57, 37, 52, 30), (28, 60, 35, 64), (35, 64, 27, 68), (27, 68, 28, 60))
            .Combine(Stippled(80, (4, 4), (30, 8), (62, 10), (74, 20), (40, 22), (22, 34), (5, 40), (76, 40), (36, 46), (18, 50), (66, 50), (48, 54), (58, 64), (70, 66), (10, 70), (44, 72)))));
        public static readonly Ncs LightweightConcrete = new("concrete, lightweight", "03 50 00", General(Motif(48,
            (8, 8, 13, 9), (13, 9, 9, 13), (9, 13, 8, 8), (32, 28, 37, 27), (37, 27, 35, 32), (35, 32, 32, 28))
            .Combine(Stippled(48, (3, 20), (6, 36), (14, 26), (18, 4), (20, 42), (22, 15), (26, 34), (29, 7), (31, 45), (38, 16), (42, 38), (45, 6), (46, 25)))));
        public static readonly Ncs Grout = new("grout", "04 05 00", Detail(Stippled(40, (3, 6), (9, 17), (14, 3), (16, 28), (22, 12), (25, 36), (31, 22), (34, 5), (37, 31), (6, 34))));
        public static readonly Ncs Brick = new("brick, common/face", "04 21 00", General(Ruled(45, 10, (0, []))));
        public static readonly Ncs ConcreteMasonryUnit = new("concrete masonry unit", "04 22 00", General(Ruled(45, 12, (0, [])).Combine(Ruled(135, 12, (0, [])))));
        public static readonly Ncs RammedEarth = new("adobe rammed earth", "04 24 00", General(Ruled(45, 14, (0, []), (7, [0, -9]))));
        public static readonly Ncs AshlarStone = new("stone, ashlar", "04 40 00", General(Ruled(45, 14, (0, []), (7, [12, -4]))));
        public static readonly Ncs RubbleStone = new("stone, rubble", "04 40 00", General(Ruled(45, 18, (0, []), (9, [2, -14]))));

        // --- [METAL_AND_WOOD]

        public static readonly Ncs Steel = new("steel and other metals", "05 05 00", General(Ruled(45, 20, (0, []), (4, []))));
        public static readonly Ncs Bronze = new("bronze brass", "05 05 00", Detail(Ruled(45, 10, (0, [12, -4]))));
        public static readonly Ncs SheetMetal = new("sheet metal and all metals", "05 50 00", [(None, HatchFill.Tinted.Solid)]);
        public static readonly Ncs WoodBlocking = new("wood blocking or shim", "06 10 00", Detail(new HatchFill.Spanning([[(0d, 0d), (1d, 1d)]])));
        public static readonly Ncs WoodFraming = new("wood framing, continuous", "06 10 00", Detail(new HatchFill.Spanning([[(0d, 0d), (1d, 1d)], [(0d, 1d), (1d, 0d)]])));

        // --- [INSULATION]

        public static readonly Ncs BlanketInsulation = new("insulation, loose fill or blanket", "07 21 00", Detail(HatchFill.Spanning.Quilt));
        public static readonly Ncs BoardInsulation = new("insulation, rigid board", "07 21 00", Detail(Ruled(0, 5, (0, [])).Combine(Ruled(90, 5, (0, [])))));

        // --- [GROUND]

        public static readonly Ncs UndisturbedEarth = new("earth, undisturbed", "31 20 00", General(Motif(24,
            (0, 0, 12, 12), (4, 0, 12, 8), (0, 4, 8, 12), (12, 12, 24, 0), (16, 12, 24, 4), (12, 8, 20, 0),
            (12, 12, 24, 24), (16, 12, 24, 20), (12, 16, 20, 24), (0, 24, 12, 12), (4, 24, 12, 16), (0, 20, 8, 12))));
        public static readonly Ncs CompactedFill = new("earthwork, compacted fill", "31 20 00", General(Motif(24,
            (2, 0, 2, 12), (6, 0, 6, 12), (10, 0, 10, 12), (12, 2, 24, 2), (12, 6, 24, 6), (12, 10, 24, 10),
            (14, 12, 14, 24), (18, 12, 18, 24), (22, 12, 22, 24), (0, 14, 12, 14), (0, 18, 12, 18), (0, 22, 12, 22))));
        public static readonly Ncs Sand = new("sand", "31 20 00", General(Stippled(28, (2, 5), (7, 19), (10, 9), (13, 25), (17, 2), (19, 15), (24, 21), (26, 10))));
        public static readonly Ncs Asphalt = new("asphalt, section", "32 10 00", General(Ruled(0, 4, (0, []))));

        private static Seq<(Option<DrawingScale> Above, HatchFill Fill)> General(HatchFill fill) => [(DrawingScale.FromTerms(1, 100).ToOption(), fill)];
        private static Seq<(Option<DrawingScale> Above, HatchFill Fill)> Detail(HatchFill fill) => [(DrawingScale.FromTerms(1, 50).ToOption(), fill)];
    }

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Din : SectionMaterial {
        public override string Name { get; }
        public override Option<Clause> Source => Publication.DinIso128Part50.At($"Annex NB, {Key}");

        // --- [GROUPS]

        public static readonly Din General = new("U", "Schnittfläche, allgemein", Always(Ruled(45, 10, (0, []))));
        public static readonly Din Natural = new("SN", "Naturstoffe", Always(Ruled(0, 10, (0, []))));
        public static readonly Din Plastic = new("SP", "Kunststoffe", Always(Ruled(45, 12, (0, [])).Combine(Ruled(135, 12, (0, [])))));

        // --- [METAL]

        public static readonly Din AlloySteel = new("SM1", "Stahl, legiert", Always(Ruled(45, 28, (0, []), (4, [14, -4]), (8, []))));
        public static readonly Din CastIron = new("SM3", "Gusseisen", Always(Ruled(45, 28, (0, []), (4, []), (8, []), (18, [14, -4]))));

        // --- [GROUND]

        public static readonly Din Sand = new("SN5", "Sand", Always(Ruled(0, 12, (0, [14, -4]), (6, [0, -16]))));
        public static readonly Din Clay = new("SN7", "Ton", Always(Ruled(0, 16, (0, []), (8, [14, -4]))));

        // --- [MASONRY_AND_CONCRETE]

        public static readonly Din Brick = new("SN41", "Mauerwerk, Ziegel", Always(Ruled(0, 16, (0, []), (4, []))));
        public static readonly Din EngineeringBrick = new("SN42", "Mauerwerk mit erhöhter Festigkeit", Always(Ruled(0, 20, (0, []), (4, []), (8, []))));
        public static readonly Din GypsumBoard = new("SN45", "Gipsplatte", Always(Ruled(0, 20, (0, [0, -6]), (5, [0, -6]))));
        public static readonly Din ReinforcedConcrete = new("SN46", "Beton, bewehrt", Always(Ruled(45, 16, (0, []), (8, [14, -4]))));
        public static readonly Din PlainConcrete = new("SN47", "Beton, unbewehrt", Always(Ruled(45, 24, (0, []), (8, [14, -4]), (16, [14, -4]))));
        public static readonly Din WatertightConcrete = new("SN50", "Beton, wasserundurchlässig", Always(Ruled(45, 24, (0, []), (8, []), (16, [14, -4]))));

        // --- [GLASS_AND_INSULATION]

        public static readonly Din Glass = new("SN51", "Glas", Always(Motif(32,
            (2, 2, 8, 8), (6, 2, 12, 8), (10, 2, 16, 8), (18, 18, 24, 24), (22, 18, 28, 24), (26, 18, 32, 24))));
        public static readonly Din Insulation = new("SN55", "Dämmstoff", Always(HatchFill.Spanning.Quilt));

        private static Seq<(Option<DrawingScale> Above, HatchFill Fill)> Always(HatchFill fill) => [(None, fill)];
    }

    public sealed class Custom : SectionMaterial {
        private Custom(string name, Seq<(Option<DrawingScale> Above, HatchFill Fill)> fills) : base(fills) => Name = name;

        public override string Name { get; }
        public override Option<Clause> Source => None;

        [MethodShape]
        public static Fin<Custom> Validated(string name, Seq<(Option<DrawingScale> Above, HatchFill Fill)> fills)
            => (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, nameof(Name)),
                Fault.Unless(fills.Tail.ForAll(static row => row.Above.IsSome) && fills.Zip(fills.Tail).ForAll(static pair => pair.First.Above.CompareTo(pair.Second.Above) < 0),
                    DraftingReason.Order, name))
                .Apply((_, _) => new Custom(name.Trim(), fills.Strict())).As();
    }
}

public sealed record MaterialLegend {
    private MaterialLegend(Seq<(SectionMaterial Material, Option<HatchFill> Fill, SheetBounds Swatch)> rows, LineGroup lines, UnitsNet.Length textHeight)
        => (Rows, Lines, TextHeight) = (rows, lines, textHeight);

    public Seq<(SectionMaterial Material, Option<HatchFill> Fill, SheetBounds Swatch)> Rows { get; }
    public LineGroup Lines { get; }
    public UnitsNet.Length TextHeight { get; }

    public static Clause Source { get; } = Publication.Iso128Part50.At("10");

    public static MaterialLegend Of(Seq<SectionMaterial> used, StyleMetrics style) {
        LineWidth pen = style.Lines.Stroke(LineRole.Hatching).Width;
        UnitsNet.Length height = style.BaselineSpacing * 2;
        UnitsNet.Length pitch = height + style.BaselineSpacing;
        return new(
            used.Distinct().Map((material, index) => (
                material,
                material.At(style.Scale, pen) || material.Fills.Last.Map(row => row.Fill.At(style.Scale, pen)),
                new SheetBounds(UnitsNet.Length.Zero, pitch * -index - height, height * 2, pitch * -index))).Strict(),
            style.Lines, style.Height);
    }

    public SheetMarks Marks
        => new(
            Rows.Map(row => (Lines.Stroke(row.Fill.IsSome ? LineRole.HatchedCut : LineRole.Cut).Width, row.Swatch.Outline)),
            Rows.Map(row => (row.Material.Name, (row.Swatch.Right + TextHeight, row.Swatch.Center.Y), TextHeight, LabelAnchor.Left)),
            Rows.Choose(static row => row.Fill.Map(fill => (fill, row.Swatch))));
}
