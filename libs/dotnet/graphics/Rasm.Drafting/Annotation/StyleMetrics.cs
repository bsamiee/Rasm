using System.Globalization;
using System.Numerics;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.Unicode;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(QuantityValue.FromTerms(1, 14), QuantityValue.FromTerms(10, 14));
    public static readonly LetteringForm TypeB = new(QuantityValue.FromTerms(1, 10), QuantityValue.FromTerms(7, 10));

    public static QuantityValue LineSpacingRatio { get; } = QuantityValue.FromTerms(3, 2);
    public static Clause Source { get; } = Publication.Iso3098.At("Tables 1 and 2");

    public QuantityValue StrokeRatio { get; }
    public QuantityValue LowercaseRatio { get; }
}

public sealed record Lettering {
    public static readonly Lettering As1100 = new(
        new(UnitsNet.Length.FromMillimeters(2.5m), (SheetSize.A1.Sides.Short, UnitsNet.Length.FromMillimeters(3.5m))),
        new(UnitsNet.Length.FromMillimeters(5), (SheetSize.A1.Sides.Short, UnitsNet.Length.FromMillimeters(7))),
        LetteringForm.TypeB) { Source = Publication.As1100Part101.At("Table 4.1") };

    public static readonly Lettering AsmeY14 = new(
        UnitsNet.Length.FromInches(0.12m),
        new(UnitsNet.Length.FromInches(0.12m), (SheetSize.AnsiC.Sides.Short, UnitsNet.Length.FromInches(0.24m))),
        LetteringForm.TypeB) { Source = Publication.AsmeY14Part2.At("Table I-1") };

    public static readonly Lettering Ncs = new(
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 32)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(7, 32)),
        LetteringForm.TypeB) { Source = Publication.Ncs.At("UDS 4.2, Graphic Conventions for Text and Notes") };

    public static Seq<UnitsNet.Length> Series { get; } = Seq(1.8m, 2.5m, 3.5m, 5m, 7m, 10m, 14m, 20m).Map(static height => UnitsNet.Length.FromMillimeters(height)).Strict();

    public SizeTable<UnitsNet.Length> Height { get; }
    public SizeTable<UnitsNet.Length> TitleHeight { get; }
    public LetteringForm Form { get; }
    public Option<Clause> Source { get; private init; }

    private Lettering(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form) => (Height, TitleHeight, Form) = (height, titleHeight, form);

    [MethodShape]
    public static Fin<Lettering> Validated(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form)
        => SheetBounds.Dimensions(height.Values + titleHeight.Values, SheetBounds.Positive)
            .Map(_ => new Lettering(height, titleHeight, form));
}

public sealed record StyleMetrics {
    private readonly Map<UnitsNet.Length, StrokeStyle> _depth;

    public SheetSize Size { get; }
    public DrawingScale Scale { get; }
    public DraftingConvention Convention { get; }
    public LineGroup Lines { get; }
    public LetteringForm Form { get; }
    public UnitsNet.Length Height { get; }
    public UnitsNet.Length LineThickness { get; }
    public UnitsNet.Length BaselineSpacing { get; }
    public DimensionMetrics Dimensions { get; }
    public CultureInfo Culture { get; init; } = CultureInfo.InvariantCulture;

    public StyleMetrics(SheetSize size, DrawingScale scale, Option<DraftingConvention> convention = default)
        : this(size, scale, convention.IfNone(() => DraftingConvention.Of(size)), None, None, None) { }

    private StyleMetrics(SheetSize size, DrawingScale scale, DraftingConvention convention, Option<UnitsNet.Length> height, Option<LetteringForm> form,
        Option<DimensionMetrics> dimensions) {
        (Size, Scale, Convention, Lines) = (size, scale, convention, convention.Lines.At(size));
        _depth = toMapUpdate(convention.Depth.Filter(static step => !QuantityValue.IsNaN(step.Beyond.Value))
            .Map(step => (step.Beyond, new StrokeStyle(LineType.Continuous, Lines.Width(step.Weight)) { Screening = step.Screening })));
        (Height, Form) = (height.IfNone(convention.Lettering.Height.At(size)), form.IfNone(convention.Lettering.Form));
        LineThickness = Height * Form.StrokeRatio;
        BaselineSpacing = Height * LetteringForm.LineSpacingRatio;
        Dimensions = dimensions.IfNone(() => DimensionMetrics.From(convention.Dimensions, Lines.Stroke(LineRole.Dimension).Width, Height, LineThickness, BaselineSpacing));
    }

    public UnitsNet.Length TitleHeight => Convention.Lettering.TitleHeight.At(Size);
    public UnitsNet.Length LowercaseHeight => Height * Form.LowercaseRatio;
    public UnitsNet.Length DescenderHeight => Height - LowercaseHeight;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length WordSpacing => LineThickness * 6;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);
    public UnitsNet.Length MinimumParallelSpacing => LineWidth.Spacing(LineThickness);
    public SheetBounds Swatch => new(UnitsNet.Length.Zero, UnitsNet.Length.Zero, BaselineSpacing * 4, BaselineSpacing * 2);

    [MethodShape]
    public static Fin<StyleMetrics> Validated(SheetSize size, DrawingScale scale, DraftingConvention convention, UnitsNet.Length height,
        Option<LetteringForm> form = default, Option<DimensionMetrics> dimensions = default)
        => (Fault.Unless(SheetBounds.Positive(height), DraftingReason.Range, height),
            Fault.Unless(dimensions.Bind(static held => held.Refused).IsNone, DraftingReason.Range, dimensions))
            .Apply((_, _) => new StyleMetrics(size, scale, convention, height, form, dimensions)).As();

    public StrokeStyle Outline(UnitsNet.Length behindCut)
        => behindCut < UnitsNet.Length.Zero
            ? Lines.Stroke(LineRole.InFront)
            : _depth.FindExactOrPredecessor(behindCut).Map(static step => step.Value).IfNone(() => Lines.Stroke(LineRole.Outline));

    // --- [PRECISION]

    public int DecimalPlaces(LengthUnit unit, int maximum = 8) => Steps(int.Max(0, maximum), unit, static digits => QuantityValue.FromPowerOfTen(1, -digits));
    public int FractionalDenominator(LengthUnit unit, int maxPower = 8) => 1 << Steps(int.Clamp(maxPower, 0, 30), unit, static power => QuantityValue.FromTerms(1, 1 << power));

    public UnitsNet.Length PrecisionStep(LengthUnit unit, bool fractional = false, int maximum = 8)
        => UnitsNet.Length.From(fractional ? QuantityValue.FromTerms(1, FractionalDenominator(unit, maximum)) : QuantityValue.FromPowerOfTen(1, -DecimalPlaces(unit, maximum)), unit);

    private int Steps(int most, LengthUnit unit, Func<int, QuantityValue> size) => Enumerable.Range(0, most).TakeWhile(step => UnitsNet.Length.From(size(step), unit) > Resolution).Count();

    // --- [MARKS]

    public DrawingMarks Legend(Seq<(string Name, DrawingMarks Sample)> key)
        => toSeq(key.DistinctBy(static entry => entry.Name, StringComparer.Ordinal)).Map((entry, index) => (entry.Name, entry.Sample, Bottom: BaselineSpacing * 3 * -index - Swatch.Height))
            .FoldMap(row => row.Sample.Moved(UnitsNet.Length.Zero, row.Bottom) with { Key = [] }
                + new DrawingMarks(Labels: [new(row.Name, (Swatch.Right + Height, row.Bottom + Swatch.Center.Y), Height, LabelAnchor.Left)]));

    public Fin<DrawingMarks> ScaleBar(UnitsNet.Length paperLength, LengthUnit unit, int divisions = 5, Option<UnitsNet.Length> division = default)
        => (Fault.Unless(SheetBounds.Positive(paperLength) && division.ForAll(SheetBounds.Positive), DraftingReason.Range, (paperLength, division)),
            Fault.Unless(divisions >= 1, DraftingReason.Range, divisions))
            .Apply((_, _) => {
                UnitsNet.Length each = division.IfNone(() => {
                    QuantityValue widest = Scale.ToModel(paperLength).As(unit) / divisions;
                    (BigInteger numerator, BigInteger denominator) = widest;
                    int power = (int)double.Floor(BigInteger.Log10(numerator) - BigInteger.Log10(denominator));
                    return UnitsNet.Length.From(Seq(10, 5, 2, 1).Map(step => QuantityValue.FromPowerOfTen(step, power)).Find(step => step <= widest)
                        .IfNone(() => QuantityValue.FromPowerOfTen(5, power - 1)), unit);
                });
                (UnitsNet.Length step, UnitsNet.Length height) = (Scale.ToPaper(each), Height / 2);
                return new DrawingMarks(
                    [(Lines.Stroke(LineRole.Dimension), new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, step * divisions, height).Outline)],
                    toSeq(Enumerable.Range(0, divisions + 1)).Map(at => new DrawingLabel(
                        string.Create(Culture, $"{(each * at).Value}") + (at == divisions ? $" {UnitsNet.Length.GetAbbreviation(each.Unit, Culture)}" : ""),
                        (step * at, height + Height), Height, LabelAnchor.Center)),
                    toSeq(Enumerable.Range(0, divisions)).Filter(int.IsEvenInteger).Map<(HatchFill, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>>)>(at => (
                        HatchFill.Tinted.Solid, [new SheetBounds(step * at, UnitsNet.Length.Zero, step * (at + 1), height).Outline])));
            }).As();

    internal DrawingLabel Written(string text, SheetBounds area, UnitsNet.Length y, UnitsNet.Length height, Option<LabelAnchor> anchor = default) {
        LabelAnchor alignment = anchor.IfNone(() => new Bidi(text, Culture).ParagraphDirection(0) is TextDirection.RightToLeft ? LabelAnchor.Right : LabelAnchor.Left);
        return new(text, (alignment switch {
            LabelAnchor.Center => area.Center.X,
            LabelAnchor.Right => area.Right - LineThickness * 4,
            LabelAnchor.Left => area.Left + LineThickness * 4,
        }, y), height, alignment);
    }

    public DrawingMarks Dimension((UnitsNet.Length X, UnitsNet.Length Y) from, (UnitsNet.Length X, UnitsNet.Length Y) to, UnitsNet.Length offset,
        string text, Option<UnitsNet.Length> textWidth = default, Option<ReadingDirection> reading = default)
        => Lined(from, to, offset, text, textWidth, reading);

    public DrawingMarks Radius((UnitsNet.Length X, UnitsNet.Length Y) center, (UnitsNet.Length X, UnitsNet.Length Y) to, string text,
        Option<UnitsNet.Length> textWidth = default, Option<ReadingDirection> reading = default)
        => Lined(center, to, None, text, textWidth, reading);

    private DrawingMarks Lined((UnitsNet.Length X, UnitsNet.Length Y) from, (UnitsNet.Length X, UnitsNet.Length Y) to,
        Option<UnitsNet.Length> offset, string text, Option<UnitsNet.Length> width, Option<ReadingDirection> reading) {
        (Complex start, Complex end) = (SheetBounds.Millimeters(from), SheetBounds.Millimeters(to));
        double span = Complex.Abs(end - start);
        if (!(span > 0d))
            return DrawingMarks.Empty;
        Complex along = (end - start) / span;
        double distance = offset.IfNone(UnitsNet.Length.Zero).Millimeters.ToDouble();
        Complex away = Complex.ImaginaryOne * along * double.CopySign(1d, distance);
        Complex shift = away * double.Abs(distance);
        (Complex first, Complex last) = (start + shift, end + shift);
        DrawingLabel label = new(text, from, Height, LabelAnchor.Center) { Width = width };
        UnitsNet.Length advance = label.Advance;
        (bool outside, bool beyond, Angle angle, UnitsNet.Length lift, UnitsNet.Length extension) = PlaceDimension(
            Scale.ToModel(UnitsNet.Length.FromMillimeters(span)), (advance, Height), Angle.FromDegrees(double.RadiansToDegrees(along.Phase)), reading, radial: offset.IsNone);
        Complex tail = along * extension.Millimeters.ToDouble();
        Complex begin = offset.IsSome ? first - tail : first;
        Complex finish = last + tail;
        Complex middle = (first + last) / 2d;
        UnitsNet.Length reach = angle == Angle.Zero ? advance * double.Abs(along.Real) + Height * double.Abs(along.Imaginary) : advance;
        Complex half = along * (reach / 2 + Dimensions.TextGap).Millimeters.ToDouble();
        Complex at = (beyond ? finish + half : middle) + Complex.ImaginaryOne * Complex.FromPolarCoordinates(lift.Millimeters.ToDouble(), angle.Radians.ToDouble());
        Complex inward = outside ? -along : along;
        DrawingMarks ends = offset.IsNone ? DrawingMarks.Empty :
            new DrawingMarks(Seq((At: start, Line: first), (At: end, Line: last)).Map(row => Stroked(
                row.At + away * double.Min(double.Abs(distance), Dimensions.ExtensionOffset.Millimeters.ToDouble()), row.Line + away * Dimensions.ExtensionOverrun.Millimeters.ToDouble())))
                + Ended(Dimensions.Start, first, inward);
        return ends + Ended(Dimensions.End, last, -inward) + new DrawingMarks(
            beyond || lift > UnitsNet.Length.Zero ? [Stroked(begin, finish)] : [Stroked(begin, middle - half), Stroked(middle + half, finish)],
            [label with { At = SheetBounds.OnPaper(at), Angle = angle }]);
    }

    private DrawingMarks Ended(Terminator end, Complex at, Complex inward) {
        Complex size = inward * Dimensions.ArrowLength.Millimeters.ToDouble();
        (Seq<Complex> outline, bool filled) = end.Shape switch {
            TerminatorShape.Circle circle => (toSeq(Range(0, 25)).Map(step => at + size * Complex.FromPolarCoordinates(circle.Radius, double.Tau * step / 24d)), circle.Filled),
            TerminatorShape.Path path => (path.Vertices.Map(vertex => at + size * new Complex(vertex.Along, vertex.Across)), path.Filled),
        };
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> drawn = outline.Map(SheetBounds.OnPaper).Strict();
        return filled ? new(Fills: [(HatchFill.Tinted.Solid, [drawn[0] == drawn[^1] ? drawn : drawn.Add(drawn[0])])]) : new([(Lines.Stroke(LineRole.Dimension), drawn)]);
    }

    private (StrokeStyle, Seq<(UnitsNet.Length X, UnitsNet.Length Y)>) Stroked(Complex from, Complex to) => (Lines.Stroke(LineRole.Dimension), [SheetBounds.OnPaper(from), SheetBounds.OnPaper(to)]);

    // --- [PLACEMENT]

    public (bool ArrowsOutside, bool TextOutside, Angle TextAngle, UnitsNet.Length TextOffset, UnitsNet.Length TailExtension) PlaceDimension(
        UnitsNet.Length modelSpan, (UnitsNet.Length Width, UnitsNet.Length Height) paperText, Angle lineAngle, Option<ReadingDirection> reading = default, bool radial = false) {
        UnitsNet.Length span = QuantityValue.IsFinite(modelSpan.Value)
            ? Scale.ToPaper(UnitsNet.Length.From(QuantityValue.Abs(modelSpan.Value), modelSpan.Unit))
            : UnitsNet.Length.Zero;
        Angle axis = ReadableAngle(lineAngle);
        UnitsNet.Length width = SheetBounds.Positive(paperText.Width) ? paperText.Width : UnitsNet.Length.Zero;
        UnitsNet.Length height = SheetBounds.Positive(paperText.Height) ? paperText.Height : UnitsNet.Length.Zero;
        (double sine, double cosine) = double.SinCosPi(axis.Degrees.ToDouble() / 180d);
        (Angle textAngle, UnitsNet.Length offset, UnitsNet.Length label) = reading.IfNone(Convention.Dimensions.Reading) switch {
            ReadingDirection.Aligned => (axis, height / 2 + Dimensions.TextGap, width),
            ReadingDirection.Unidirectional => (Angle.Zero, UnitsNet.Length.Zero, width * double.Abs(cosine) + height * double.Abs(sine)),
        };
        UnitsNet.Length gap = Dimensions.TextGap * 2;
        UnitsNet.Length arrows = Dimensions.ArrowLength * ((radial ? 0d : Dimensions.Start.Shape.InwardReach) + Dimensions.End.Shape.InwardReach);
        bool textOutside = span < label + gap;
        bool arrowsOutside = span < arrows + gap + (textOutside ? UnitsNet.Length.Zero : label);
        return (arrowsOutside, textOutside, textAngle, offset, arrowsOutside
            ? Dimensions.ArrowLength + Dimensions.ExtensionOverrun
            : (!radial && Dimensions.Start.HasLineExtension) || Dimensions.End.HasLineExtension ? Dimensions.ExtensionOverrun : UnitsNet.Length.Zero);
    }

    public static Angle ReadableAngle(Angle lineAngle)
        => QuantityValue.IsFinite(lineAngle.Value)
            ? (lineAngle.Degrees % 180) switch {
                var degrees when degrees > 90 => Angle.FromDegrees(degrees - 180),
                var degrees when degrees <= -90 => Angle.FromDegrees(degrees + 180),
                var degrees => Angle.FromDegrees(degrees),
            }
            : Angle.Zero;
}
