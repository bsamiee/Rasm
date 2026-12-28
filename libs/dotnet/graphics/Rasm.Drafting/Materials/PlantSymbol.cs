using MathNet.Numerics;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PlantStem {
    Sign,
    Measured,
    Dot,
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class PlantStatus {
    public static readonly PlantStatus Existing = new(LineType.Continuous, LineWeight.Narrow, LineWeight.Wide, crossed: false, Hedgerow(slanted: true), Publication.Iso11091.At("3.20 and 3.22"));
    public static readonly PlantStatus Proposed = new(LineType.Continuous, LineWeight.Wide, LineWeight.Narrow, crossed: true, Hedgerow(slanted: false), Publication.Iso11091.At("3.21 and 3.23"));
    public static readonly PlantStatus Removed = new(LineType.Dashed, LineWeight.Narrow, LineWeight.Narrow, crossed: false, Hedgerow(slanted: true), Publication.Iso11091.At("3.9"));

    public LineType Type { get; }
    public LineWeight Crown { get; }
    public LineWeight Stem { get; }
    public bool Crossed { get; }
    public HatchFill.Spanning Hedge { get; }
    public Clause Source { get; }

    public StrokeStyle Stroke(LineGroup lines, LineWeight weight) => new(Type, lines.Width(weight), LineCap.Butt);

    private static HatchFill.Spanning Hedgerow(bool slanted)
        => new([
            toSeq(Generate.LinearSpacedMap(49, 0d, 2d, static at => (Along: at, Across: 0.08d + 0.05d * double.SinPi(2d * at) + 0.03d * double.SinPi(5d * at)))).Strict(),
            toSeq(Generate.LinearSpacedMap(49, 0d, 2d, static at => (Along: at, Across: 0.92d + 0.05d * double.SinPi(3d * at) + 0.03d * double.SinPi(4d * at)))).Strict(),
            .. slanted ? Seq(Seq((Along: 0.3d, Across: 0.1d), (Along: 0.7d, Across: 0.9d)), Seq((Along: 1.3d, Across: 0.1d), (Along: 1.7d, Across: 0.9d))) : [],
        ], repeat: 2d);
}

public sealed record PlantSymbol {
    private PlantSymbol(
        string name, Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> forms, PlantStem stem, double stemShare)
        => (Name, Forms, Stem, StemShare) = (name, forms, stem, stemShare);

    public string Name { get; }
    public Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> Forms { get; }
    public PlantStem Stem { get; }
    public double StemShare { get; }
    public Option<Clause> Source { get; private init; }

    // --- [FIGURES]

    public static Seq<(double X, double Y)> Circle { get; } = Rim(48, static _ => 1d);
    public static Seq<Seq<(double X, double Y)>> Cross { get; } = [[(-1d, 0d), (1d, 0d)], [(0d, -1d), (0d, 1d)]];

    public static Seq<(double X, double Y)> Lobed(int lobes, double depth) => Rim(lobes * 8, turn => 1d - depth * (1d - double.Abs(double.SinPi(lobes * turn / 2d))));

    public static Seq<(double X, double Y)> Spiked(int points, double depth) => Rim(points * 2, turn => double.IsEvenInteger(double.Round(turn * points)) ? 1d : 1d - depth);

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

    public static readonly PlantSymbol Iso11091 = new("tree", [(None, [Circle], [], None)], PlantStem.Measured, 0.2d) { Source = Publication.Iso11091.At("3.22 and 3.23") };
    public static readonly PlantSymbol Iso11091Shrub = new("shrub or plant", [(None, [Circle], [], None)], PlantStem.Dot, 0.12d) { Source = Publication.Iso11091.At("3.18") };
    public static readonly PlantSymbol NcsDeciduous = new("tree, deciduous", [(None, [
        Circle.Map(static at => (0.95d * at.X + 0.05d, 0.97d * at.Y - 0.03d)).Strict(), Circle.Map(static at => (0.95d * at.X - 0.05d, 0.97d * at.Y + 0.03d)).Strict(),
    ], [], None)], PlantStem.Sign, 0.12d) { Source = Publication.Ncs.At("UDS 6.2, 32 93 00") };
    public static readonly PlantSymbol NcsGeneric = new("tree, generic", [(None, [Lobed(13, 0.1d)], [], None)], PlantStem.Sign, 0.12d) { Source = Publication.Ncs.At("UDS 6.2, 32 93 00") };

    // --- [DETAILED]

    public static readonly PlantSymbol Broadleaf = Detailed("broadleaf tree", Lobed(13, 0.1d), Forked(7, 0.1d, 0.45d, 0.85d), PlantStem.Measured, 0.05d);
    public static readonly PlantSymbol Conifer = Detailed("conifer", Spiked(24, 0.12d), Spokes(12, 0.1d, 1d), PlantStem.Measured, 0.05d);
    public static readonly PlantSymbol Palm = Detailed("palm", Spiked(11, 0.65d), Spokes(11, 0.08d, 1d), PlantStem.Measured, 0.08d);
    public static readonly PlantSymbol Shrub = Detailed("shrub", Lobed(7, 0.12d), Spokes(7, 0.2d, 0.6d), PlantStem.Dot, 0.12d);

    private static PlantSymbol Detailed(string name, Seq<(double X, double Y)> rim, Seq<Seq<(double X, double Y)>> limbs, PlantStem stem, double stemShare)
        => new(name, [
            (None, [rim], [], None),
            (DrawingScale.FromTerms(1, 500).ToOption(), [rim], limbs, None),
            (DrawingScale.FromTerms(1, 200).ToOption(), [rim], limbs, new HatchFill.Tinted(Ratio.FromPercent(15))),
        ], stem, stemShare);

    [MethodShape]
    public static Fin<PlantSymbol> Validated(
        string name, Seq<(Option<DrawingScale> Above, Seq<Seq<(double X, double Y)>> Rims, Seq<Seq<(double X, double Y)>> Limbs, Option<HatchFill> Fill)> forms, PlantStem stem, double stemShare)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, nameof(Name)),
            Fault.Unless(forms.Head.Exists(static row => row.Above.IsNone), DraftingReason.Missing, nameof(Forms)),
            Fault.Unless(forms.Zip(forms.Tail).ForAll(static pair => pair.First.Above.CompareTo(pair.Second.Above) < 0), DraftingReason.Order, name),
            Fault.Unless(forms.ForAll(static row => !row.Rims.IsEmpty && (row.Rims + row.Limbs).ForAll(static line => line.Count > 1)), DraftingReason.Empty, nameof(Forms)),
            Fault.Unless(Enum.IsDefined(stem) && stemShare is > 0d and <= 1d
                && forms.ForAll(static row => (row.Rims + row.Limbs).ForAll(static line => line.ForAll(static at => double.IsFinite(at.X) && double.IsFinite(at.Y)))),
                DraftingReason.Range, (stem, stemShare)))
            .Apply((_, _, _, _, _) => new PlantSymbol(name.Trim(), forms.Strict(), stem, stemShare)).As();

    // --- [MARKS]

    public Fin<DrawingMarks> At(UnitsNet.Length crown, DrawingScale scale, PlantStatus status, LineGroup lines, Option<UnitsNet.Length> trunk = default)
        => (Fault.Unless(SheetBounds.Positive(crown), DraftingReason.Range, crown), Fault.Unless(trunk.ForAll(SheetBounds.Positive), DraftingReason.Range, trunk))
            .Apply((_, _) => {
                (_, Seq<Seq<(double X, double Y)>> rims, Seq<Seq<(double X, double Y)>> limbs, Option<HatchFill> tint) =
                    Forms.Filter(row => row.Above.ForAll(limit => scale > limit)).Last.IfNone(Forms[0]);
                (StrokeStyle rim, StrokeStyle limb, StrokeStyle stem) = (status.Stroke(lines, status.Crown), status.Stroke(lines, LineWeight.Narrow), status.Stroke(lines, status.Stem));
                UnitsNet.Length across = trunk.Filter(_ => Stem is PlantStem.Measured && !status.Crossed).IfNone(crown * StemShare);
                bool solid = Stem is PlantStem.Dot || (!status.Crossed && scale.ToPaper(across) < stem.Width.MinimumGap + stem.Width.Width);
                return new DrawingMarks(
                    rims.Map(line => (Style: rim, Points: Sized(line, crown))) + limbs.Map(line => (Style: limb, Points: Sized(line, crown)))
                        + ((solid, status.Crossed) switch {
                            (true, _) => [],
                            (false, true) => Cross,
                            (false, false) => [Circle],
                        }).Map(line => (Style: stem, Points: Sized(line, across))),
                    Fills: tint.ToSeq().Map(fill => (Fill: fill, Outline: Sized(rims[0], crown)))
                        + (solid ? Seq<(HatchFill Fill, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Outline)>((HatchFill.Tinted.Solid, Sized(Circle, across))) : []));
            }).As();

    private static Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Sized(Seq<(double X, double Y)> figure, UnitsNet.Length diameter)
        => figure.Map(at => (X: diameter * (at.X / 2d), Y: diameter * (at.Y / 2d))).Strict();
}
