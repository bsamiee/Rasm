using Rasm.Drafting.Sheets;
using Rasm.Drafting.Scales;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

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
        (Angle textAngle, UnitsNet.Length offset, UnitsNet.Length label) = mode switch {
            TextOrientation.Aligned => (axis, height / 2 + Dimensions.TextGap, width),
            TextOrientation.Unidirectional => (Angle.Zero, UnitsNet.Length.Zero, axis.Degrees switch {
                var degrees when degrees == QuantityValue.Zero => width,
                var degrees when degrees == 90 => height,
                _ => width * double.Abs(double.Cos(axis.Radians.ToDouble())) + height * double.Abs(double.Sin(axis.Radians.ToDouble())),
            }),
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
            textAngle,
            offset,
            inverted
                ? Dimensions.ArrowLength + Dimensions.ExtensionOverrun
                : Dimensions.Start.HasLineExtension || Dimensions.End.HasLineExtension ? Dimensions.ExtensionOverrun : UnitsNet.Length.Zero);
    }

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
