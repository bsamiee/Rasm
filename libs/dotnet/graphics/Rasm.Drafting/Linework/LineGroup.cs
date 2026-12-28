using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWeight {
    public static readonly LineWeight Fine = new();
    public static readonly LineWeight Narrow = new();
    public static readonly LineWeight Medium = new();
    public static readonly LineWeight Wide = new();
    public static readonly LineWeight ExtraWide = new();
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineRole {

    // --- [OBJECTS]

    public static readonly LineRole Outline = new(LineType.Continuous, LineWeight.Wide, Construction("01.2.3"));
    public static readonly LineRole Hidden = new(LineType.Dashed, LineWeight.Narrow, Construction("02.1.3"));
    public static readonly LineRole Cut = new(LineType.Continuous, LineWeight.ExtraWide, Construction("01.3.1"));
    public static readonly LineRole HatchedCut = new(LineType.Continuous, LineWeight.Wide, Construction("01.2.1"));
    public static readonly LineRole InFront = new(LineType.LongDashedDotted, LineWeight.Wide, Construction("04.2.2"));
    public static readonly LineRole HiddenInFront = new(LineType.LongDashedDoubleDotted, LineWeight.Wide, Construction("05.2.1"));
    public static readonly LineRole Tangent = new(LineType.Continuous, LineWeight.Narrow, Publication.Iso128Part24.At("Table 1, 01.1.1"));
    public static readonly LineRole Phantom = new(LineType.LongDashedDoubleDotted, LineWeight.Narrow, Construction("05.1.1"));
    public static readonly LineRole Excluded = new(LineType.Dotted, LineWeight.Narrow, Construction("07.1.1"));
    public static readonly LineRole Reinforcement = new(LineType.Continuous, LineWeight.ExtraWide, Construction("01.3.2"));

    // --- [SYMBOLS]

    public static readonly LineRole MaterialBoundary = new(LineType.Continuous, LineWeight.Narrow, Construction("01.1.1"));
    public static readonly LineRole Hatching = new(LineType.Continuous, LineWeight.Fine, Construction("01.1.2"));
    public static readonly LineRole Opening = new(LineType.Continuous, LineWeight.Narrow, Construction("01.1.3"));
    public static readonly LineRole Dimension = new(LineType.Continuous, LineWeight.Narrow, Construction("01.1.8"));
    public static readonly LineRole Break = new(LineType.Continuous, LineWeight.Narrow, Construction("01.1.14"));
    public static readonly LineRole Center = new(LineType.LongDashedDotted, LineWeight.Narrow, Construction("04.1.2"));
    public static readonly LineRole CuttingPlane = new(LineType.LongDashedDotted, LineWeight.Wide, Construction("04.2.1"));
    public static readonly LineRole Reference = new(LineType.LongDashedDotted, LineWeight.ExtraWide, Construction("04.3.1"));
    public static readonly LineRole ContractBoundary = new(LineType.LongDashedDotted, LineWeight.ExtraWide, Construction("04.3.3"));
    public static readonly LineRole Border = new(LineType.Continuous, LineWeight.ExtraWide, Publication.Ncs.At("UDS 4.2"));

    public LineType Type { get; }
    public LineWeight Weight { get; }
    public Clause Source { get; }

    private static Clause Construction(string number) => Publication.Iso128Part23.At($"Table 1, {number}");
}

public sealed record LineGroup {
    private LineGroup(LineWidth fine, LineWidth narrow, LineWidth medium, LineWidth wide, LineWidth extraWide, HashMap<LineRole, LineWeight> weights = default)
        => (Fine, Narrow, Medium, Wide, ExtraWide, Weights) = (fine, narrow, medium, wide, extraWide, weights);

    public LineWidth Fine { get; }
    public LineWidth Narrow { get; }
    public LineWidth Medium { get; }
    public LineWidth Wide { get; }
    public LineWidth ExtraWide { get; }
    public HashMap<LineRole, LineWeight> Weights { get; }
    public Option<Clause> Source { get; private init; }

    // --- [ISO_128]

    public static readonly LineGroup Group025 = Iso(LineWidth.Width013, LineWidth.Width018, LineWidth.Width025, LineWidth.Width050);
    public static readonly LineGroup Group035 = Iso(LineWidth.Width018, LineWidth.Width025, LineWidth.Width035, LineWidth.Width070);
    public static readonly LineGroup Group050 = Iso(LineWidth.Width025, LineWidth.Width035, LineWidth.Width050, LineWidth.Width100);
    public static readonly LineGroup Group070 = Iso(LineWidth.Width035, LineWidth.Width050, LineWidth.Width070, LineWidth.Width140);
    public static readonly LineGroup Group100 = Iso(LineWidth.Width050, LineWidth.Width070, LineWidth.Width100, LineWidth.Width200);

    public static Seq<LineGroup> Iso128 { get; } = [Group025, Group035, Group050, Group070, Group100];

    private static LineGroup Iso(LineWidth narrow, LineWidth medium, LineWidth wide, LineWidth extraWide)
        => new(narrow, narrow, medium, wide, extraWide) { Source = Publication.Iso128Part23.At("Table 2") };

    // --- [UNITED_STATES]

    private static readonly LineWidth s_thin = LineWidth.Validated(UnitsNet.Length.FromMillimeters(0.3m)).ThrowIfFail();
    private static readonly LineWidth s_thick = LineWidth.Validated(UnitsNet.Length.FromMillimeters(0.6m)).ThrowIfFail();

    public static readonly LineGroup Asme = new(s_thin, s_thin, s_thin, s_thick, s_thick) { Source = Publication.AsmeY14Part2.At("2.1") };
    public static readonly LineGroup Ncs = new(
        LineWidth.Width018, LineWidth.Width025, LineWidth.Width035, LineWidth.Width050, LineWidth.Width070,
        HashMap((LineRole.Outline, LineWeight.Medium), (LineRole.Cut, LineWeight.Wide))) { Source = Publication.Ncs.At("UDS 4.2, Lines") };

    [MethodShape]
    public static Fin<LineGroup> Validated(
        LineWidth fine, LineWidth narrow, LineWidth medium, LineWidth wide, LineWidth extraWide, HashMap<LineRole, LineWeight> weights = default)
        => Fault.Unless(fine <= narrow && narrow <= medium && medium <= wide && wide <= extraWide, DraftingReason.Order, (fine, narrow, medium, wide, extraWide))
            .Map(_ => new LineGroup(fine, narrow, medium, wide, extraWide, weights));

    // --- [STROKES]

    public LineWidth Width(LineWeight weight) => weight.Map(fine: Fine, narrow: Narrow, medium: Medium, wide: Wide, extraWide: ExtraWide);

    public StrokeStyle Stroke(LineRole role, Option<LineCap> cap = default)
        => new(role.Type, Width(Weights.Find(role).IfNone(role.Weight)), cap.IfNone(LineCap.Butt));

    public Seq<StrokeStyle> StandardStrokes()
        => (toSeq(LineType.Items).Map(type => new StrokeStyle(type, Narrow, LineCap.Butt))
            + toSeq(LineRole.Items).Map(role => Stroke(role)).Filter(static style => !style.IsContinuous)).Distinct();

    // --- [HATCHING]

    public HatchFill.Lined Hatching => HatchingFor(UnitsNet.Length.Zero);

    public HatchFill.Lined HatchingFor(UnitsNet.Length span, Option<Angle> angle = default) {
        LineWidth pen = Stroke(LineRole.Hatching).Width;
        UnitsNet.Length spacing = pen.Width * 10;
        return HatchFill.Lined.Ruled(
            angle.Filter(static value => QuantityValue.IsFinite(value.Value)).IfNone(Angle.FromDegrees(45)),
            SheetBounds.Positive(span) ? UnitMath.Clamp(span / 20, pen.MinimumGap, spacing * 4) : spacing,
            [(UnitsNet.Length.Zero, [])]);
    }

    public static Option<LineGroup> Nearest(UnitsNet.Length wide)
        => SheetBounds.Positive(wide) ? Optional(Iso128.MinBy(group => LineWidth.Ratio(group.Wide.Width, wide))) : None;
}
