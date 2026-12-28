using System.ComponentModel;
using MathNet.Numerics;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class PlantStatus {
    public static readonly PlantStatus Existing = new(
        "existing", LineType.Continuous, LineWeight.Narrow, LineWeight.Wide, crossed: false, Hedgerow(slanted: true), Publication.Iso11091.At("3.20 and 3.22"));
    public static readonly PlantStatus Proposed = new(
        "proposed", LineType.Continuous, LineWeight.Wide, LineWeight.Narrow, crossed: true, Hedgerow(slanted: false), Publication.Iso11091.At("3.21 and 3.23"));
    public static readonly PlantStatus Removed = new("to be removed", LineType.Dashed, LineWeight.Narrow, LineWeight.Narrow, crossed: false, Hedgerow(slanted: true), Publication.Iso11091.At("3.9"));

    public string Name { get; }
    public LineType Type { get; }
    public LineWeight Crown { get; }
    public LineWeight Stem { get; }
    public bool Crossed { get; }
    internal HatchFill.Spanning Figure { get; }
    public Clause Source { get; }

    internal StrokeStyle Stroke(StyleMetrics style, LineWeight weight) => new(Type, style.Lines.Width(weight));

    [Description("A hedge along the longest side of a closed outline in the model")]
    public DrawingMarks Hedge(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> outline, StyleMetrics style)
        => Along(outline.Map(at => (style.Scale.ToPaper(at.X), style.Scale.ToPaper(at.Y))), style) with { Key = [($"hedge, {Name}", Along(style.Swatch.Outline, style))] };

    private DrawingMarks Along(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> outline, StyleMetrics style) => new(Figure.Lines(outline).Map(line => (Stroke(style, Crown), line)));

    private static HatchFill.Spanning Hedgerow(bool slanted)
        => new([
            toSeq(Generate.LinearSpacedMap(49, 0d, 2d, static at => (Along: at, Across: 0.08d + 0.05d * double.SinPi(2d * at) + 0.03d * double.SinPi(5d * at)))).Strict(),
            toSeq(Generate.LinearSpacedMap(49, 0d, 2d, static at => (Along: at, Across: 0.92d + 0.05d * double.SinPi(3d * at) + 0.03d * double.SinPi(4d * at)))).Strict(),
            .. slanted ? Seq(Seq((Along: 0.3d, Across: 0.1d), (Along: 0.7d, Across: 0.9d)), Seq((Along: 1.3d, Across: 0.1d), (Along: 1.7d, Across: 0.9d))) : [],
        ], repeat: 2d);
}

[Description("A specimen or nursery stock. Crown and stem are diameters. The clear stem runs from the ground to the underside of the crown")]
public sealed record Plant(string Kind, PlantSymbol Symbol, PlantStatus Status, UnitsNet.Length Height, UnitsNet.Length Crown, UnitsNet.Length Stem, UnitsNet.Length ClearStem) {
    public Fin<DrawingMarks> Plan(StyleMetrics style)
        => Symbol.Marks(Crown, Status, style, Stem).Map(marks => marks with { Key = [Key(style)] });

    public Fin<DrawingMarks> Elevation(StyleMetrics style) {
        UnitsNet.Length width = style.Scale.ToPaper(Crown) / 2;
        UnitsNet.Length top = style.Scale.ToPaper(Height);
        UnitsNet.Length baseHeight = style.Scale.ToPaper(ClearStem);
        UnitsNet.Length half = style.Scale.ToPaper(Stem) / 2;
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> stem = [(-half, UnitsNet.Length.Zero), (-half, baseHeight), (half, baseHeight), (half, UnitsNet.Length.Zero)];
        return Fault.Unless(SheetBounds.Positive(Height) && SheetBounds.Positive(Crown) && SheetBounds.Positive(Stem) && ClearStem >= UnitsNet.Length.Zero && ClearStem < Height,
                DraftingReason.Range, this)
            .Map(_ => new DrawingMarks(Symbol.Form(style).Rims.Map(line => (Style: Status.Stroke(style, Status.Crown), Points: line.Map(at =>
                    (X: width * at.X, Y: baseHeight + (top - baseHeight) * ((at.Y + 1d) / 2d))).Strict()))
                + (baseHeight > UnitsNet.Length.Zero ? Seq((Style: Status.Stroke(style, Status.Stem), Points: stem)) : []), Key: [Key(style)]));
    }

    private (string Name, DrawingMarks Sample) Key(StyleMetrics style) => ($"{Kind}, {Status.Name}", Symbol.Key(Status, style).Sample);
}

public sealed record PlantSymbol {
    private PlantSymbol(
        string name, Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> forms,
        double stemShare, bool stemMeasured = false, bool stemSolid = false)
        => (Name, Forms, StemShare, StemMeasured, StemSolid) = (name, forms, stemShare, stemMeasured, stemSolid);

    public string Name { get; }
    public Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> Forms { get; }
    [Description("Share of the crown the trunk is drawn at, where its diameter is not measured or not given")]
    public double StemShare { get; }
    [Description("The trunk of a plant that stands is drawn at its measured diameter")]
    public bool StemMeasured { get; }
    public bool StemSolid { get; }
    public Option<Clause> Source { get; private init; }

    // --- [FIGURES]

    public static Seq<(double X, double Y)> Circle { get; } = Rim(48, static _ => 1d);
    public static Seq<Seq<(double X, double Y)>> Cross { get; } = [[(-1d, 0d), (1d, 0d)], [(0d, -1d), (0d, 1d)]];

    public static Seq<(double X, double Y)> Lobed(int lobes, double depth) => Rim(lobes * 8, turn => 1d - depth * (1d - double.Abs(double.SinPi(lobes * turn / 2d))));

    public static Seq<(double X, double Y)> Spiked(int points, double depth) => Rim(points * 2, turn => double.IsEvenInteger(double.Round(turn * points, MidpointRounding.ToEven)) ? 1d : 1d - depth);

    public static Seq<Seq<(double X, double Y)>> Spokes(int count, double inner, double outer)
        => toSeq(Range(0, count)).Map(at => Seq(Polar(2d * at / count, inner), Polar(2d * at / count, outer))).Strict();

    public static Seq<Seq<(double X, double Y)>> Forked(int count, double inner, double fork, double outer)
        => toSeq(Range(0, count)).Map(static at => 2d * at).Bind(turn => Seq(
            Seq(Polar(turn / count, inner), Polar(turn / count, fork), Polar((turn + 0.4d) / count, outer)),
            Seq(Polar(turn / count, fork), Polar((turn - 0.4d) / count, outer)))).Strict();

    private static Seq<(double X, double Y)> Rim(int sides, Func<double, double> radius)
        => toSeq(Generate.LinearSpacedMap(sides + 1, 0d, 2d, turn => Polar(turn, radius(turn)))).Strict();

    private static (double X, double Y) Polar(double turn, double radius) => (radius * double.CosPi(turn), radius * double.SinPi(turn));

    // --- [PUBLISHED]

    public static readonly PlantSymbol Iso11091 = new("tree", [(None, [Circle], [], None)], 0.2d, stemMeasured: true) { Source = Publication.Iso11091.At("3.22 and 3.23") };
    public static readonly PlantSymbol Iso11091Shrub = new("shrub or plant", [(None, [Circle], [], None)], 0.12d, stemSolid: true) { Source = Publication.Iso11091.At("3.18") };
    public static readonly PlantSymbol NcsDeciduous = new("tree, deciduous", [(None, [
        Circle.Map(static at => (0.95d * at.X + 0.05d, 0.97d * at.Y - 0.03d)).Strict(), Circle.Map(static at => (0.95d * at.X - 0.05d, 0.97d * at.Y + 0.03d)).Strict(),
    ], [], None)], 0.12d) { Source = Publication.Ncs.At("UDS 6.2, 32 93 00") };
    public static readonly PlantSymbol NcsGeneric = new("tree, generic", [(None, [Lobed(13, 0.1d)], [], None)], 0.12d) { Source = Publication.Ncs.At("UDS 6.2, 32 93 00") };

    // --- [DETAILED]

    public static readonly PlantSymbol Broadleaf = Detailed("broadleaf tree", Lobed(13, 0.1d), Forked(7, 0.1d, 0.45d, 0.85d), 0.05d);
    public static readonly PlantSymbol Conifer = Detailed("conifer", Spiked(24, 0.12d), Spokes(12, 0.1d, 1d), 0.05d);
    public static readonly PlantSymbol Palm = Detailed("palm", Spiked(11, 0.65d), Spokes(11, 0.08d, 1d), 0.08d);
    public static readonly PlantSymbol Shrub = Detailed("shrub", Lobed(7, 0.12d), Spokes(7, 0.2d, 0.6d), 0.12d, solid: true);

    private static PlantSymbol Detailed(string name, Seq<(double X, double Y)> rim, Seq<Seq<(double X, double Y)>> limbs, double stemShare, bool solid = false)
        => new(name, [
            (None, [rim], [], None),
            (DrawingScale.FromTerms(1, 500).ToOption(), [rim], limbs, None),
            (DrawingScale.FromTerms(1, 200).ToOption(), [rim], limbs, new HatchFill.Tinted(Ratio.FromPercent(15))),
        ], stemShare, stemMeasured: !solid, stemSolid: solid);

    [MethodShape]
    public static Fin<PlantSymbol> Validated(
        string name, Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> forms,
        double stemShare, bool stemMeasured = false, bool stemSolid = false)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, nameof(Name)),
            Fault.Unless(forms.Head.Exists(static row => row.Above.IsNone), DraftingReason.Missing, nameof(Forms)),
            Fault.Unless(forms.Zip(forms.Tail).ForAll(static pair => pair.First.Above.CompareTo(pair.Second.Above) < 0), DraftingReason.Order, name),
            Fault.Unless(forms.ForAll(static row => !row.Rims.IsEmpty && (row.Rims + row.Limbs).ForAll(static line => line.Count > 1)), DraftingReason.Empty, nameof(Forms)),
            Fault.Unless(stemShare is > 0d and <= 1d
                && forms.ForAll(static row => (row.Rims + row.Limbs).ForAll(static line => line.ForAll(static at => double.IsFinite(at.X) && double.IsFinite(at.Y)))),
                DraftingReason.Range, stemShare))
            .Apply((_, _, _, _, _) => new PlantSymbol(name.Trim(), forms.Strict(), stemShare, stemMeasured, stemSolid)).As();

    // --- [MARKS]

    [Description("One plant about the origin, from the diameters of its crown and trunk in the model")]
    public Fin<DrawingMarks> Marks(UnitsNet.Length crown, PlantStatus status, StyleMetrics style, Option<UnitsNet.Length> trunk = default)
        => (Fault.Unless(SheetBounds.Positive(crown), DraftingReason.Range, crown), Fault.Unless(trunk.ForAll(SheetBounds.Positive), DraftingReason.Range, trunk))
            .Apply((_, _) => Drawn(style.Scale.ToPaper(crown), trunk.Map(style.Scale.ToPaper), status, style) with { Key = [Key(status, style)] }).As();

    [Description("Name and status of this plant with its sample for a legend, as the marks of a plant state it")]
    public (string Name, DrawingMarks Sample) Key(PlantStatus status, StyleMetrics style)
        => ($"{Name}, {status.Name}", Drawn(style.Swatch.Height, None, status, style).Moved(style.Swatch.Center.X, style.Swatch.Center.Y));

    internal (Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill) Form(StyleMetrics style)
        => Forms.Filter(row => row.Above.ForAll(limit => style.Scale > limit)).Last.IfNone(Forms[0]);

    private DrawingMarks Drawn(UnitsNet.Length crown, Option<UnitsNet.Length> trunk, PlantStatus status, StyleMetrics style) {
        (_, Seq<Seq<(double X, double Y)>> rims, Seq<Seq<(double X, double Y)>> limbs, Option<HatchFill> tint) =
            Form(style);
        (StrokeStyle rim, StrokeStyle limb, StrokeStyle stem) = (status.Stroke(style, status.Crown), status.Stroke(style, LineWeight.Narrow), status.Stroke(style, status.Stem));
        UnitsNet.Length across = trunk.Filter(_ => StemMeasured && !status.Crossed).IfNone(crown * StemShare);
        bool solid = StemSolid || (!status.Crossed && across < stem.Width.MinimumGap + stem.Width.Width);
        return SectionMaterial.Filled(tint.Map(fill => fill.At(style.Scale, style.Lines.Stroke(LineRole.Hatching).Width)), rim, [Sized(rims[0], crown)], style) + new DrawingMarks(
            rims.Tail.Map(line => (Style: rim, Points: Sized(line, crown))) + limbs.Map(line => (Style: limb, Points: Sized(line, crown)))
                + ((solid, status.Crossed) switch {
                    (true, _) => [],
                    (false, true) => Cross,
                    (false, false) => [Circle],
                }).Map(line => (Style: stem, Points: Sized(line, across))),
            Fills: solid ? [(HatchFill.Tinted.Solid, [Sized(Circle, across)])] : []);
    }

    private static Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Sized(Seq<(double X, double Y)> figure, UnitsNet.Length diameter)
        => figure.Map(at => (X: diameter * (at.X / 2d), Y: diameter * (at.Y / 2d))).Strict();
}
