using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(divisor: 14, lowercase: 10, pitch: 21);
    public static readonly LetteringForm TypeB = new(divisor: 10, lowercase: 7, pitch: 15);

    internal int Divisor { get; }
    internal int Lowercase { get; }
    internal int Pitch { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringStandard {
    public static readonly LetteringStandard Iso3098 = new(
        UnitsNet.Length.FromMillimeters(3.5m),
        static size => UnitsNet.Length.FromMillimeters(size.Sides.Long <= SheetSize.Standard.A2.Sides.Long ? 2.5m : 3.5m));
    public static readonly LetteringStandard AsmeY142 = new(zoneHeight: UnitsNet.Length.FromInches(0.24m), height: static _ => UnitsNet.Length.FromInches(0.12m));

    public UnitsNet.Length ZoneHeight { get; }

    [UseDelegateFromConstructor]
    public partial UnitsNet.Length Height(SheetSize size);
}

public closed record TerminatorShape {
    public sealed record Blank : TerminatorShape;

    public sealed record Circle(double Radius) : TerminatorShape;

    public sealed record Path(Seq<(double Along, double Across)> Vertices, bool Filled) : TerminatorShape;
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {
    private static Seq<(double Along, double Across)> Arrow { get; } = [(1d, -0.25d), (0d, 0d), (1d, 0.25d)];

    public static readonly Terminator ClosedArrow = new(1, new TerminatorShape.Path(Arrow, Filled: true));
    public static readonly Terminator OpenArrow = new(1, new TerminatorShape.Path(Arrow, Filled: false));
    public static readonly Terminator Oblique = new(1, new TerminatorShape.Path([(-0.5d, -0.5d), (0.5d, 0.5d)], Filled: false));
    public static readonly Terminator Dot = new(QuantityValue.FromTerms(1, 2), new TerminatorShape.Circle(0.5d));

    private readonly QuantityValue _proportion;
    public TerminatorShape Shape { get; }

    public UnitsNet.Length Length(UnitsNet.Length letteringHeight) => letteringHeight * _proportion;
}

public sealed record DimensionMetrics(
    Terminator Start, Terminator End, Terminator Leader, UnitsNet.Length ArrowLength, UnitsNet.Length LeaderArrowLength, UnitsNet.Length TextGap,
    UnitsNet.Length ExtensionOffset, UnitsNet.Length ExtensionOverrun, UnitsNet.Length BaselineSpacing, UnitsNet.Length LeaderLanding) {
    internal static DimensionMetrics From(Terminator terminator, UnitsNet.Length height, UnitsNet.Length thickness, UnitsNet.Length characterSpacing, UnitsNet.Length lineSpacing) {
        UnitsNet.Length arrow = terminator.Length(height);
        return new(terminator, terminator, terminator, arrow, arrow, characterSpacing, thickness * 8, thickness * 8, lineSpacing * 2, thickness * 20);
    }

    internal bool Measured => DraftingConvention.Measured(ArrowLength) && DraftingConvention.Measured(LeaderArrowLength)
        && DraftingConvention.Measured(TextGap) && DraftingConvention.Measured(ExtensionOffset) && DraftingConvention.Measured(ExtensionOverrun)
        && DraftingConvention.Measured(BaselineSpacing) && DraftingConvention.Measured(LeaderLanding);
}

public sealed record StyleMetrics {

    // --- [LETTERING]

    public StyleMetrics(SheetSize size, DraftingConvention convention, DrawingScale scale, Option<LetteringForm> form = default)
        : this(size, convention, scale, convention.Lettering.Height(size), form.IfNone(LetteringForm.TypeB), None) { }

    private StyleMetrics(SheetSize size, DraftingConvention convention, DrawingScale scale, UnitsNet.Length height, LetteringForm form,
        Option<DimensionMetrics> dimensions) {
        (Size, Convention, Scale, Form, Height) = (size, convention, scale, form, height);
        LineThickness = Height / Form.Divisor;
        BaselineSpacing = LineThickness * Form.Pitch;
        Dimensions = dimensions.IfNone(() => DimensionMetrics.From(convention.Terminator, Height, LineThickness, CharacterSpacing, BaselineSpacing));
    }

    public SheetSize Size { get; }
    public DraftingConvention Convention { get; }
    public DrawingScale Scale { get; }
    public LetteringForm Form { get; }
    public UnitsNet.Length Height { get; }
    public UnitsNet.Length LineThickness { get; }
    public UnitsNet.Length BaselineSpacing { get; }
    public UnitsNet.Length LowercaseHeight => LineThickness * Form.Lowercase;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);

    // --- [DIMENSIONING]

    public DimensionMetrics Dimensions { get; }

    public static Fin<StyleMetrics> Validated(SheetSize size, DraftingConvention convention, DrawingScale scale, UnitsNet.Length height,
        Option<LetteringForm> form = default, Option<DimensionMetrics> dimensions = default)
        => (guard<Error>(DraftingConvention.Measured(height) && height > UnitsNet.Length.Zero, () => new DraftingReason.LetteringHeight(height)).ToFin(),
            dimensions.Traverse(static held => guard<Error>(held.Measured, () => new DraftingReason.DimensionLengths(held)).ToFin().Map(_ => held)).As())
            .Apply((_, held) => new StyleMetrics(size, convention, scale, height, form.IfNone(LetteringForm.TypeB), held)).As();
}
