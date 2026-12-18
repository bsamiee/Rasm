using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextOrientation {
    Aligned,
    Unidirectional,
}

public enum DimensionFit {
    Inside,
    ArrowsOutside,
    TextOutside,
    BothOutside,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(divisor: 14, lowercase: 10, pitch: 21);
    public static readonly LetteringForm TypeB = new(divisor: 10, lowercase: 7, pitch: 15);

    internal int Divisor { get; }
    internal int Lowercase { get; }
    internal int Pitch { get; }

    public QuantityValue StrokeRatio => QuantityValue.FromTerms(1, Divisor);
    public QuantityValue LowercaseRatio => QuantityValue.FromTerms(Lowercase, Divisor);
    public QuantityValue LineSpacingRatio => QuantityValue.FromTerms(Pitch, Divisor);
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

    public UnitsNet.Length TitleHeight(SheetSize size) => Height(size) * 2;
}

public closed record TerminatorShape {
    public sealed record Blank : TerminatorShape;

    public sealed record Circle(double Radius) : TerminatorShape;

    public sealed record Path(Seq<(double Along, double Across)> Vertices, bool Filled) : TerminatorShape;

    public double InwardReach => this switch {
        Blank => 0d,
        Circle circle => circle.Radius,
        Path path => double.Max(0d, path.Vertices.Map(static point => point.Along).Max(0d)),
    };
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {
    private static Seq<(double Along, double Across)> Arrow { get; } = [(1d, -0.25d), (0d, 0d), (1d, 0.25d)];

    public static readonly Terminator ClosedArrow = new(1, new TerminatorShape.Path(Arrow, Filled: true));
    public static readonly Terminator OpenArrow = new(1, new TerminatorShape.Path(Arrow, Filled: false));
    public static readonly Terminator Oblique = new(1, new TerminatorShape.Path([(-0.5d, -0.5d), (0.5d, 0.5d)], Filled: false));
    public static readonly Terminator Dot = new(QuantityValue.FromTerms(1, 2), new TerminatorShape.Circle(0.5d));

    public QuantityValue Proportion { get; }
    public TerminatorShape Shape { get; }
    public bool HasLineExtension => this == Oblique;

    public UnitsNet.Length Length(UnitsNet.Length letteringHeight) => letteringHeight * Proportion;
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

    public static Fin<DimensionMetrics> Validated(
        Terminator start, Terminator end, Terminator leader, UnitsNet.Length arrowLength, UnitsNet.Length leaderArrowLength, UnitsNet.Length textGap,
        UnitsNet.Length extensionOffset, UnitsNet.Length extensionOverrun, UnitsNet.Length baselineSpacing, UnitsNet.Length leaderLanding) {
        DimensionMetrics candidate = new(start, end, leader, arrowLength, leaderArrowLength, textGap, extensionOffset, extensionOverrun, baselineSpacing, leaderLanding);
        return candidate.Measured ? candidate : new DraftingReason.DimensionLengths(candidate);
    }

    public DimensionMetrics Scaled(DrawingScale scale)
        => new(Start, End, Leader, scale.ToModel(ArrowLength), scale.ToModel(LeaderArrowLength), scale.ToModel(TextGap),
            scale.ToModel(ExtensionOffset), scale.ToModel(ExtensionOverrun), scale.ToModel(BaselineSpacing), scale.ToModel(LeaderLanding));

    public UnitsNet.Length TierOffset(UnitsNet.Length firstOffset, int tier)
        => firstOffset < UnitsNet.Length.Zero ? firstOffset - BaselineSpacing * tier : firstOffset + BaselineSpacing * tier;
}

public sealed record DimensionPlacement(DimensionFit Fit, Angle TextAngle, UnitsNet.Length TextOffset, bool ArrowsInverted, UnitsNet.Length TailExtension);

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
    public UnitsNet.Length DescenderHeight => Height - LowercaseHeight;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length WordSpacing => LineThickness * 6;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);
    public UnitsNet.Length ModelHeight => Scale.ToModel(Height);
    public UnitsNet.Length MinimumParallelSpacing => UnitMath.Max(LineThickness * 2, UnitsNet.Length.FromMillimeters(0.7m));

    // --- [DIMENSIONING]

    public DimensionMetrics Dimensions { get; }
    public DimensionMetrics ModelDimensions => Dimensions.Scaled(Scale);

    public int DecimalPlaces(LengthUnit unit, int maximum = 8)
        => Enumerable.Range(0, int.Max(0, maximum))
            .TakeWhile(digits => UnitsNet.Length.From(QuantityValue.FromPowerOfTen(1, -digits), unit) > Resolution)
            .Count();

    public int FractionalDenominator(LengthUnit unit, int maxPower = 8)
        => 1 << Enumerable.Range(0, int.Clamp(maxPower, 0, 30))
            .TakeWhile(power => UnitsNet.Length.From(QuantityValue.FromTerms(1, 1 << power), unit) > Resolution)
            .Count();

    public UnitsNet.Length PrecisionStep(LengthUnit unit, bool fractional = false, int maximum = 8)
        => fractional
            ? UnitsNet.Length.From(QuantityValue.FromTerms(1, FractionalDenominator(unit, maximum)), unit)
            : UnitsNet.Length.From(QuantityValue.FromPowerOfTen(1, -DecimalPlaces(unit, maximum)), unit);

    public DimensionPlacement PlaceDimension(UnitsNet.Length modelSpan, UnitsNet.Length textWidth, Angle lineAngle, Option<TextOrientation> orientation = default)
        => PlaceDimension(modelSpan, (textWidth, Height), lineAngle, orientation);

    public DimensionPlacement PlaceDimension(UnitsNet.Length modelSpan, (UnitsNet.Length Width, UnitsNet.Length Height) paperText,
        Angle lineAngle, Option<TextOrientation> orientation = default) {
        UnitsNet.Length span = QuantityValue.IsFinite(modelSpan.Value)
            ? Scale.ToPaper(UnitsNet.Length.From(QuantityValue.Abs(modelSpan.Value), modelSpan.Unit))
            : UnitsNet.Length.Zero;
        TextOrientation mode = orientation.IfNone(Convention.TextOrientation);
        Angle axis = ReadableAngle(lineAngle);
        UnitsNet.Length width = DraftingConvention.Positive(paperText.Width) ? paperText.Width : UnitsNet.Length.Zero;
        UnitsNet.Length height = DraftingConvention.Positive(paperText.Height) ? paperText.Height : UnitsNet.Length.Zero;
        UnitsNet.Length label = mode switch {
            TextOrientation.Aligned => width,
            TextOrientation.Unidirectional => Projected(width, height, axis),
        };
        UnitsNet.Length gap = Dimensions.TextGap * 2;
        UnitsNet.Length arrows = Dimensions.ArrowLength * (Dimensions.Start.Shape.InwardReach + Dimensions.End.Shape.InwardReach);
        DimensionFit fit = (span >= arrows + label + gap, span >= label + gap, span >= arrows + gap) switch {
            (true, _, _) => DimensionFit.Inside,
            (false, true, _) => DimensionFit.ArrowsOutside,
            (false, false, true) => DimensionFit.TextOutside,
            (false, false, false) => DimensionFit.BothOutside,
        };
        bool inverted = fit is DimensionFit.ArrowsOutside or DimensionFit.BothOutside;
        return new(
            fit,
            mode is TextOrientation.Aligned ? axis : Angle.Zero,
            mode switch {
                TextOrientation.Aligned => height / 2 + Dimensions.TextGap,
                TextOrientation.Unidirectional => UnitsNet.Length.Zero,
            },
            inverted,
            inverted
                ? Dimensions.ArrowLength + Dimensions.ExtensionOverrun
                : Dimensions.Start.HasLineExtension || Dimensions.End.HasLineExtension ? Dimensions.ExtensionOverrun : UnitsNet.Length.Zero);
    }

    private static UnitsNet.Length Projected(UnitsNet.Length width, UnitsNet.Length height, Angle axis)
        => axis.Degrees switch {
            var degrees when degrees == QuantityValue.Zero => width,
            var degrees when degrees == 90 => height,
            _ => width * double.Abs(double.Cos(axis.Radians.ToDouble())) + height * double.Abs(double.Sin(axis.Radians.ToDouble())),
        };

    public static Angle ReadableAngle(Angle lineAngle, TextOrientation orientation = TextOrientation.Aligned)
        => orientation switch {
            TextOrientation.Unidirectional => Angle.Zero,
            TextOrientation.Aligned => QuantityValue.IsFinite(lineAngle.Value)
                ? ((lineAngle.Degrees % 360 + 540) % 360 - 180) switch {
                    var degrees when degrees > 90 => Angle.FromDegrees(degrees - 180),
                    var degrees when degrees <= -90 => Angle.FromDegrees(degrees + 180),
                    var degrees => Angle.FromDegrees(degrees),
                }
                : Angle.Zero,
        };

    public static Fin<StyleMetrics> Validated(SheetSize size, DraftingConvention convention, DrawingScale scale, UnitsNet.Length height,
        Option<LetteringForm> form = default, Option<DimensionMetrics> dimensions = default)
        => (guard<Error>(DraftingConvention.Positive(height), () => new DraftingReason.LetteringHeight(height)).ToFin(),
            dimensions.Traverse(static held => guard<Error>(held.Measured, () => new DraftingReason.DimensionLengths(held)).ToFin().Map(_ => held)).As())
            .Apply((_, held) => new StyleMetrics(size, convention, scale, height, form.IfNone(LetteringForm.TypeB), held)).As();
}
