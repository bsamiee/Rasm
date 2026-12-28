using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StyleMetrics {
    public StyleMetrics(SheetSize size, DrawingScale scale, Option<DraftingConvention> convention = default)
        : this(size, scale, convention.IfNone(size.Convention), None, None, None) { }

    private StyleMetrics(SheetSize size, DrawingScale scale, DraftingConvention convention, Option<UnitsNet.Length> height, Option<LetteringForm> form,
        Option<DimensionMetrics> dimensions) {
        (Size, Scale, Convention, Lines) = (size, scale, convention, convention.Lines.At(size));
        (Height, Form) = (height.IfNone(convention.Lettering.Height.At(size)), form.IfNone(convention.Lettering.Form));
        LineThickness = Height / Form.Divisor;
        BaselineSpacing = LineThickness * Form.Pitch;
        Dimensions = dimensions.IfNone(() => DimensionMetrics.From(convention.Dimensions, Lines.Stroke(LineRole.Dimension).Width, Height, LineThickness, BaselineSpacing));
    }

    public SheetSize Size { get; }
    public DrawingScale Scale { get; }
    public DraftingConvention Convention { get; }
    public LineGroup Lines { get; }
    public LetteringForm Form { get; }
    public UnitsNet.Length Height { get; }
    public UnitsNet.Length LineThickness { get; }
    public UnitsNet.Length BaselineSpacing { get; }
    public UnitsNet.Length TitleHeight => Convention.Lettering.TitleHeight.At(Size);
    public UnitsNet.Length LowercaseHeight => LineThickness * Form.Lowercase;
    public UnitsNet.Length DescenderHeight => Height - LowercaseHeight;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length WordSpacing => LineThickness * 6;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);
    public UnitsNet.Length MinimumParallelSpacing => UnitMath.Max(LineThickness * 2, UnitsNet.Length.FromMillimeters(0.7m));

    public DimensionMetrics Dimensions { get; }

    [MethodShape]
    public static Fin<StyleMetrics> Validated(SheetSize size, DrawingScale scale, DraftingConvention convention, UnitsNet.Length height,
        Option<LetteringForm> form = default, Option<DimensionMetrics> dimensions = default)
        => Fault.Unless(SheetBounds.Positive(height), DraftingReason.Range, height).Map(_ => new StyleMetrics(size, scale, convention, height, form, dimensions));

    // --- [PRECISION]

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

    // --- [PLACEMENT]

    public (bool ArrowsOutside, bool TextOutside, Angle TextAngle, UnitsNet.Length TextOffset, UnitsNet.Length TailExtension) PlaceDimension(
        UnitsNet.Length modelSpan, (UnitsNet.Length Width, UnitsNet.Length Height) paperText, Angle lineAngle, Option<TextOrientation> orientation = default) {
        UnitsNet.Length span = QuantityValue.IsFinite(modelSpan.Value)
            ? Scale.ToPaper(UnitsNet.Length.From(QuantityValue.Abs(modelSpan.Value), modelSpan.Unit))
            : UnitsNet.Length.Zero;
        Angle axis = ReadableAngle(lineAngle);
        UnitsNet.Length width = SheetBounds.Positive(paperText.Width) ? paperText.Width : UnitsNet.Length.Zero;
        UnitsNet.Length height = SheetBounds.Positive(paperText.Height) ? paperText.Height : UnitsNet.Length.Zero;
        (Angle textAngle, UnitsNet.Length offset, UnitsNet.Length label) = orientation.IfNone(Convention.Dimensions.TextOrientation) switch {
            TextOrientation.Aligned => (axis, height / 2 + Dimensions.TextGap, width),
            TextOrientation.Unidirectional => (Angle.Zero, UnitsNet.Length.Zero, axis.Degrees switch {
                var degrees when degrees == QuantityValue.Zero => width,
                var degrees when degrees == 90 => height,
                _ => width * double.Abs(double.Cos(axis.Radians.ToDouble())) + height * double.Abs(double.Sin(axis.Radians.ToDouble())),
            }),
        };
        UnitsNet.Length gap = Dimensions.TextGap * 2;
        UnitsNet.Length arrows = Dimensions.ArrowLength * (Dimensions.Start.Shape.InwardReach + Dimensions.End.Shape.InwardReach);
        (bool arrowsOutside, bool textOutside) = (span >= arrows + label + gap, span >= label + gap, span >= arrows + gap) switch {
            (true, _, _) => (false, false),
            (false, true, _) => (true, false),
            (false, false, true) => (false, true),
            (false, false, false) => (true, true),
        };
        return (arrowsOutside, textOutside, textAngle, offset, arrowsOutside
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
}
