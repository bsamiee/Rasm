using System.ComponentModel;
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
    public static readonly LetteringForm TypeA = new(QuantityValue.FromTerms(1, 14), QuantityValue.FromTerms(10, 14), QuantityValue.FromTerms(21, 14));
    public static readonly LetteringForm TypeB = new(QuantityValue.FromTerms(1, 10), QuantityValue.FromTerms(7, 10), QuantityValue.FromTerms(15, 10));

    public QuantityValue StrokeRatio { get; }
    public QuantityValue LowercaseRatio { get; }
    public QuantityValue LineSpacingRatio { get; }

    public static Clause Source { get; } = Publication.Iso3098.At("Tables 1 and 2");
}

public sealed record Lettering {
    private Lettering(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form) => (Height, TitleHeight, Form) = (height, titleHeight, form);

    public SizeTable<UnitsNet.Length> Height { get; }
    public SizeTable<UnitsNet.Length> TitleHeight { get; }
    public LetteringForm Form { get; }
    public Option<Clause> Source { get; private init; }

    public static Seq<UnitsNet.Length> Series { get; } = Seq(1.8m, 2.5m, 3.5m, 5m, 7m, 10m, 14m, 20m).Map(static height => UnitsNet.Length.FromMillimeters(height)).Strict();

    // --- [PUBLISHED]

    public static readonly Lettering As1100 = new(
        new(UnitsNet.Length.FromMillimeters(2.5m), (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(3.5m))),
        new(UnitsNet.Length.FromMillimeters(5), (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(7))),
        LetteringForm.TypeB) { Source = Publication.As1100Part101.At("Table 4.1") };
    public static readonly Lettering AsmeY14 = new(
        UnitsNet.Length.FromInches(0.12m),
        new(UnitsNet.Length.FromInches(0.12m), (UnitsNet.Length.FromInches(17), UnitsNet.Length.FromInches(0.24m))),
        LetteringForm.TypeB) { Source = Publication.AsmeY14Part2.At("Table I-1") };
    public static readonly Lettering Ncs = new(
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 32)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(7, 32)),
        LetteringForm.TypeB) { Source = Publication.Ncs.At("UDS 4.2, Graphic Conventions for Text and Notes") };

    [MethodShape]
    public static Fin<Lettering> Validated(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form)
        => Seq(height, titleHeight).Bind(static table => table.Value.Cons(table.Larger.Map(static row => row.Value)))
            .Map(static (size, index) => Fault.Unless(SheetBounds.Positive(size), DraftingReason.Range, size, index)).Traverse(static held => held).As()
            .Map(_ => new Lettering(height, titleHeight, form));
}

public sealed record StyleMetrics {
    public StyleMetrics(SheetSize size, DrawingScale scale, Option<DraftingConvention> convention = default)
        : this(size, scale, convention.IfNone(() => DraftingConvention.Of(size)), None, None, None) { }

    private StyleMetrics(SheetSize size, DrawingScale scale, DraftingConvention convention, Option<UnitsNet.Length> height, Option<LetteringForm> form,
        Option<DimensionMetrics> dimensions) {
        (Size, Scale, Convention, Lines) = (size, scale, convention, convention.Lines.At(size));
        (Height, Form) = (height.IfNone(convention.Lettering.Height.At(size)), form.IfNone(convention.Lettering.Form));
        LineThickness = Height * Form.StrokeRatio;
        BaselineSpacing = Height * Form.LineSpacingRatio;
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
    public UnitsNet.Length LowercaseHeight => Height * Form.LowercaseRatio;
    public UnitsNet.Length DescenderHeight => Height - LowercaseHeight;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length WordSpacing => LineThickness * 6;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);
    public UnitsNet.Length MinimumParallelSpacing => UnitMath.Max(LineThickness * 2, UnitsNet.Length.FromMillimeters(0.7m));

    public DimensionMetrics Dimensions { get; }

    [Description("The outline of what lies at a distance behind the cut, in the model, by the depths of the practice")]
    public StrokeStyle Outline(UnitsNet.Length behindCut)
        => behindCut < UnitsNet.Length.Zero
            ? Lines.Stroke(LineRole.InFront)
            : toSeq(Convention.Depth.Filter(step => step.Beyond <= behindCut).OrderBy(static step => step.Beyond)).Last.Match(
                Some: step => new StrokeStyle(LineType.Continuous, Lines.Width(step.Weight)) { Screening = step.Screening },
                None: () => Lines.Stroke(LineRole.Outline));

    [MethodShape]
    public static Fin<StyleMetrics> Validated(SheetSize size, DrawingScale scale, DraftingConvention convention, UnitsNet.Length height,
        Option<LetteringForm> form = default, Option<DimensionMetrics> dimensions = default)
        => (Fault.Unless(SheetBounds.Positive(height), DraftingReason.Range, height),
            Fault.Unless(dimensions.Bind(static held => held.Refused).IsNone, DraftingReason.Range, dimensions))
            .Apply((_, _) => new StyleMetrics(size, scale, convention, height, form, dimensions)).As();

    // --- [PRECISION]

    public int DecimalPlaces(LengthUnit unit, int maximum = 8) => Steps(int.Max(0, maximum), unit, static digits => QuantityValue.FromPowerOfTen(1, -digits));

    public int FractionalDenominator(LengthUnit unit, int maxPower = 8) => 1 << Steps(int.Clamp(maxPower, 0, 30), unit, static power => QuantityValue.FromTerms(1, 1 << power));

    public UnitsNet.Length PrecisionStep(LengthUnit unit, bool fractional = false, int maximum = 8)
        => UnitsNet.Length.From(fractional ? QuantityValue.FromTerms(1, FractionalDenominator(unit, maximum)) : QuantityValue.FromPowerOfTen(1, -DecimalPlaces(unit, maximum)), unit);

    private int Steps(int most, LengthUnit unit, Func<int, QuantityValue> size) => Enumerable.Range(0, most).TakeWhile(step => UnitsNet.Length.From(size(step), unit) > Resolution).Count();

    // --- [MARKS]

    internal DrawingLabel Written(string text, SheetBounds area, UnitsNet.Length y, UnitsNet.Length height, Option<LabelAnchor> anchor = default)
        => anchor.IfNone(() => new Bidi(text, CultureInfo.InvariantCulture).ParagraphDirection(0) is TextDirection.RightToLeft ? LabelAnchor.Right : LabelAnchor.Left) switch {
            LabelAnchor.Center => new(text, (area.Center.X, y), height, LabelAnchor.Center),
            LabelAnchor.Right => new(text, (area.Right - LineThickness * 4, y), height, LabelAnchor.Right),
            LabelAnchor.Left => new(text, (area.Left + LineThickness * 4, y), height, LabelAnchor.Left),
        };

    public SheetBounds Swatch => new(UnitsNet.Length.Zero, UnitsNet.Length.Zero, BaselineSpacing * 4, BaselineSpacing * 2);

    [Description("One row for each name, downward from the origin. Marks state in their key what they show. Give a name in another language to put it in the legend")]
    public DrawingMarks Legend(Seq<(string Name, DrawingMarks Sample)> key)
        => toSeq(key.DistinctBy(static entry => entry.Name, StringComparer.Ordinal)).Map((entry, index) => (entry.Name, entry.Sample, Bottom: BaselineSpacing * 3 * -index - Swatch.Height))
            .Fold(new DrawingMarks(), (rows, row) => rows + row.Sample.Moved(UnitsNet.Length.Zero, row.Bottom) with { Key = [] }
                + new DrawingMarks(Labels: [new(row.Name, (Swatch.Right + Height, row.Bottom + Swatch.Center.Y), Height, LabelAnchor.Left)]));

    [Description("A bar as long as divisions of 1, 2 or 5 in a unit fit into a length on paper, or of a division you state")]
    public Fin<DrawingMarks> ScaleBar(UnitsNet.Length paperLength, LengthUnit unit, int divisions = 5, Option<UnitsNet.Length> division = default)
        => (Fault.Unless(SheetBounds.Positive(paperLength) && division.ForAll(SheetBounds.Positive), DraftingReason.Range, (paperLength, division)),
            Fault.Unless(divisions >= 1, DraftingReason.Range, divisions))
            .Apply((_, _) => {
                QuantityValue widest = Scale.ToModel(paperLength).As(unit) / divisions;
                int power = (int)double.Floor(double.Log10(widest.ToDouble()));
                UnitsNet.Length each = division.IfNone(() => UnitsNet.Length.From(Seq(5, 2, 1).Map(step => QuantityValue.FromPowerOfTen(step, power)).Find(step => step <= widest)
                    .IfNone(QuantityValue.FromPowerOfTen(1, power)), unit));
                (UnitsNet.Length step, UnitsNet.Length height) = (Scale.ToPaper(each), Height / 2);
                return new DrawingMarks(
                    [(Lines.Stroke(LineRole.Dimension), new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, step * divisions, height).Outline)],
                    toSeq(Enumerable.Range(0, divisions + 1)).Map(at => new DrawingLabel(
                        string.Create(CultureInfo.InvariantCulture, $"{(each * at).Value}") + (at == divisions ? $" {UnitsNet.Length.GetAbbreviation(each.Unit, CultureInfo.InvariantCulture)}" : ""),
                        (step * at, height + Height), Height, LabelAnchor.Center)),
                    toSeq(Enumerable.Range(0, divisions)).Filter(int.IsEvenInteger).Map<(HatchFill, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>>)>(at => (
                        HatchFill.Tinted.Solid, [new SheetBounds(step * at, UnitsNet.Length.Zero, step * (at + 1), height).Outline])));
            }).As();

    [Description("A dimension between two points on paper, its line at a distance to the left of the way from the first to the second. Its text stands level, over a line that lies and beside one that climbs")]
    public DrawingMarks Dimension(
        (UnitsNet.Length X, UnitsNet.Length Y) from, (UnitsNet.Length X, UnitsNet.Length Y) to, UnitsNet.Length offset, string text)
        => Between(from, to, (start, end, along) => {
            double distance = double.Abs(offset.Millimeters.ToDouble());
            Complex away = Complex.ImaginaryOne * along * (offset < UnitsNet.Length.Zero ? -1d : 1d);
            (bool outside, _, _, _, UnitsNet.Length tail) = PlaceDimension(
                Scale.ToModel(UnitsNet.Length.FromMillimeters(Complex.Abs(end - start))), (UnitsNet.Length.Zero, Height), Angle.FromRadians(along.Phase), ReadingDirection.Unidirectional);
            (Complex first, Complex last, Complex beyond) = (start + away * distance, end + away * distance, along * tail.Millimeters.ToDouble());
            return new DrawingMarks(Seq((At: start, Line: first), (At: end, Line: last)).Map(row => Stroked(
                    row.At + away * double.Min(distance, Dimensions.ExtensionOffset.Millimeters.ToDouble()), row.Line + away * Dimensions.ExtensionOverrun.Millimeters.ToDouble())))
                + Lined(first - beyond, last + beyond, away, text)
                + Ended(Dimensions.Start, first, outside ? -along : along) + Ended(Dimensions.End, last, outside ? along : -along);
        });

    [Description("A radius from its center to the curve, with the arrow on the curve")]
    public DrawingMarks Radius((UnitsNet.Length X, UnitsNet.Length Y) center, (UnitsNet.Length X, UnitsNet.Length Y) to, string text)
        => Between(center, to, (start, end, along) => Lined(start, end, Complex.ImaginaryOne * along * double.CopySign(1d, along.Real), text) + Ended(Dimensions.End, end, -along));

    private static DrawingMarks Between(
        (UnitsNet.Length X, UnitsNet.Length Y) from, (UnitsNet.Length X, UnitsNet.Length Y) to, Func<Complex, Complex, Complex, DrawingMarks> drawn) {
        (Complex start, Complex end) = (HatchFill.Millimeters(from), HatchFill.Millimeters(to));
        return Complex.Abs(end - start) is > 0d and var span ? drawn(start, end, (end - start) / span) : new();
    }

    private DrawingMarks Lined(Complex from, Complex to, Complex away, string text) {
        double gap = Dimensions.TextGap.Millimeters.ToDouble();
        bool lies = double.Abs(away.Imaginary) >= double.Abs(away.Real);
        Complex at = (from + to) / 2d + (lies ? away * double.Sign(away.Imaginary) * (Height.Millimeters.ToDouble() / 2d + gap) : away * 2d * gap);
        return new([Stroked(from, to)], [new(text, OnPaper(at), Height, lies ? LabelAnchor.Center : away.Real < 0d ? LabelAnchor.Right : LabelAnchor.Left)]);
    }

    private DrawingMarks Ended(Terminator end, Complex at, Complex inward) {
        Complex size = inward * end.Length(Height).Millimeters.ToDouble();
        (Seq<Complex> outline, bool filled) = end.Shape switch {
            TerminatorShape.Circle circle => (toSeq(Range(0, 25)).Map(step => at + size * Complex.FromPolarCoordinates(circle.Radius, double.Tau * step / 24d)), circle.Filled),
            TerminatorShape.Path path => (path.Vertices.Map(vertex => at + size * new Complex(vertex.Along, vertex.Across)), path.Filled),
        };
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> drawn = outline.Map(OnPaper).Strict();
        return filled ? new(Fills: [(HatchFill.Tinted.Solid, [drawn[0] == drawn[^1] ? drawn : drawn.Add(drawn[0])])]) : new([(Lines.Stroke(LineRole.Dimension), drawn)]);
    }

    private (StrokeStyle, Seq<(UnitsNet.Length X, UnitsNet.Length Y)>) Stroked(Complex from, Complex to) => (Lines.Stroke(LineRole.Dimension), [OnPaper(from), OnPaper(to)]);

    private static (UnitsNet.Length X, UnitsNet.Length Y) OnPaper(Complex millimeters) => (UnitsNet.Length.FromMillimeters(millimeters.Real), UnitsNet.Length.FromMillimeters(millimeters.Imaginary));

    // --- [PLACEMENT]

    [Description("Where the arrows and text of one dimension go. Its text reads as the practice says, or as you state for this one")]
    public (bool ArrowsOutside, bool TextOutside, Angle TextAngle, UnitsNet.Length TextOffset, UnitsNet.Length TailExtension) PlaceDimension(
        UnitsNet.Length modelSpan, (UnitsNet.Length Width, UnitsNet.Length Height) paperText, Angle lineAngle, Option<ReadingDirection> reading = default) {
        UnitsNet.Length span = QuantityValue.IsFinite(modelSpan.Value)
            ? Scale.ToPaper(UnitsNet.Length.From(QuantityValue.Abs(modelSpan.Value), modelSpan.Unit))
            : UnitsNet.Length.Zero;
        Angle axis = ReadableAngle(lineAngle);
        UnitsNet.Length width = SheetBounds.Positive(paperText.Width) ? paperText.Width : UnitsNet.Length.Zero;
        UnitsNet.Length height = SheetBounds.Positive(paperText.Height) ? paperText.Height : UnitsNet.Length.Zero;
        (Angle textAngle, UnitsNet.Length offset, UnitsNet.Length label) = reading.IfNone(Convention.Dimensions.Reading) switch {
            ReadingDirection.Aligned => (axis, height / 2 + Dimensions.TextGap, width),
            ReadingDirection.Unidirectional => (Angle.Zero, UnitsNet.Length.Zero, axis.Degrees switch {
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

    [Description("Angle at which text along a line reads from the bottom or the right of the sheet")]
    public static Angle ReadableAngle(Angle lineAngle)
        => QuantityValue.IsFinite(lineAngle.Value)
            ? ((lineAngle.Degrees % 360 + 540) % 360 - 180) switch {
                var degrees when degrees > 90 => Angle.FromDegrees(degrees - 180),
                var degrees when degrees <= -90 => Angle.FromDegrees(degrees + 180),
                var degrees => Angle.FromDegrees(degrees),
            }
            : Angle.Zero;
}
