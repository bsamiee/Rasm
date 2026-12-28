using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Scales;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<QuantityValue>(SkipToString = true, SkipIFormattable = true, SkipIParsable = true)]
[ValidationError<Fault<DraftingReason>>]
public sealed partial class DrawingScale {
    public static DrawingScale Full { get; } = new(QuantityValue.One);

    public (BigInteger Paper, BigInteger Model) Terms {
        get {
            (BigInteger paper, BigInteger model) = _value;
            return (paper, model);
        }
    }

    public UnitsNet.Length ToModel(UnitsNet.Length paper) => paper / _value;
    public UnitsNet.Length ToPaper(UnitsNet.Length model) => model * _value;
    public UnitsNet.Area ToModel(UnitsNet.Area paper) => paper / (_value * _value);
    public UnitsNet.Area ToPaper(UnitsNet.Area model) => model * (_value * _value);
    public double PaperPerModel => _value.ToDouble();
    public double ModelPerPaper => QuantityValue.Inverse(_value).ToDouble();
    public bool IsFull => _value == QuantityValue.One;

    public DrawingScale Inverse() => new(QuantityValue.Inverse(_value));
    public DrawingScale Compose(DrawingScale other) => new(QuantityValue.Reduce(_value * other._value));
    public DrawingScale RelativeTo(DrawingScale other) => new(QuantityValue.Reduce(_value / other._value));
    public QuantityValue RelativeError(DrawingScale other)
        => QuantityValue.Abs(_value - other._value) / (_value <= other._value ? _value : other._value);

    internal DrawingScale ClosestBetween(DrawingScale lower, DrawingScale upper)
        => _value * _value <= lower._value * upper._value ? lower : upper;

    [MethodShape]
    public static Fin<DrawingScale> Validated(QuantityValue ratio) => TryCreate(ratio, out DrawingScale? scale, out Fault<DraftingReason>? fault) ? scale : fault;

    public static Fin<DrawingScale> FromTerms(BigInteger paper, BigInteger model)
        => Fault.Unless(paper > 0 && model > 0, DraftingReason.Range, (paper, model))
            .Map(_ => new DrawingScale(QuantityValue.Reduce(QuantityValue.FromTerms(paper, model))));

    public static Fin<DrawingScale> Between(UnitsNet.Length paper, UnitsNet.Length model)
        => Fault.Unless(SheetBounds.Positive(paper) && SheetBounds.Positive(model), DraftingReason.Range, (paper, model)).Bind(_ => Validated(paper / model));

    public static Fin<DrawingScale> Observed(double paperPerModel)
        => paperPerModel is > 0d and < double.PositiveInfinity
            ? Validated(paperPerModel < 1d && 1d / paperPerModel is var inverse && double.IsFinite(inverse)
                ? QuantityValue.Inverse(QuantityValue.FromDoubleRounded(inverse))
                : QuantityValue.FromDoubleRounded(paperPerModel))
            : Validated(paperPerModel);

    public static Fin<DrawingScale> Parse(string text)
        => (text.Split(':'), text.Split('=')) switch {
            ([var paper, var model], _) => (Term(text, paper), Term(text, model)).Apply(static (drawn, actual) => FromTerms(drawn, actual)).As().Bind(static scale => scale),
            (_, [var paper, var model]) => (FeetInches(text, paper), FeetInches(text, model)).Apply(static (drawn, actual) => Between(drawn, actual)).As().Bind(static scale => scale),
            _ => Fault.Of(DraftingReason.Unreadable, text),
        };

    private static Fin<BigInteger> Term(string text, string term)
        => BigInteger.TryParse(term.AsSpan().Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && value.Sign > 0
            ? value
            : Fault.Of(DraftingReason.Unreadable, text);

    private static Fin<UnitsNet.Length> FeetInches(string text, string side)
        => Imperial.Match(side) is { Success: true, Groups: var groups }
            ? (Whole(groups["feet"]) * 12 + Whole(groups["inches"]) + QuantityValue.FromTerms(Whole(groups["numerator"]), Whole(groups["denominator"], absent: 1))) switch {
                var inches when QuantityValue.IsFinite(inches) => UnitsNet.Length.FromInches(inches),
                _ => Fault.Of(DraftingReason.Unreadable, text),
            }
            : Fault.Of(DraftingReason.Unreadable, text);

    private static BigInteger Whole(Group digits, int absent = 0) => digits.Success ? BigInteger.Parse(digits.ValueSpan, NumberStyles.None, CultureInfo.InvariantCulture) : absent;

    [GeneratedRegex("""^\s*(?=.*\d)(?:(?<feet>\d+)\s*'\s*-?\s*)?(?:(?:(?<inches>\d+)(?:\s+(?<numerator>\d+)/(?<denominator>\d+))?|(?<numerator>\d+)/(?<denominator>\d+))\s*")?\s*$""",
        RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Imperial { get; }

    public override string ToString() {
        (BigInteger paper, BigInteger model) = Terms;
        return string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}");
    }

    static partial void ValidateFactoryArguments(ref Fault<DraftingReason>? validationError, ref QuantityValue value)
        => (validationError, value) = QuantityValue.IsFinite(value) && value > QuantityValue.Zero
            ? (null, QuantityValue.Reduce(value))
            : (Fault.Of(DraftingReason.Range, value), value);
}

public sealed record ScaleBar {
    private ScaleBar(DrawingScale scale, UnitsNet.Length division, int count) => (Scale, Division, Count) = (scale, division, count);

    public DrawingScale Scale { get; }
    public UnitsNet.Length Division { get; }
    public int Count { get; }
    public UnitsNet.Length PaperLength => Scale.ToPaper(Division) * Count;

    public static Clause Source { get; } = Publication.Ncs.At("UDS 4.2, Scale");

    [MethodShape]
    public static Fin<ScaleBar> Validated(DrawingScale scale, UnitsNet.Length division, int count)
        => (Fault.Unless(SheetBounds.Positive(division), DraftingReason.Range, division), Fault.Unless(count >= 1, DraftingReason.Range, count))
            .Apply((_, _) => new ScaleBar(scale, division, count)).As();

    public static Fin<ScaleBar> Fitting(DrawingScale scale, UnitsNet.Length paperLength, LengthUnit unit, int divisions = 5)
        => (Fault.Unless(SheetBounds.Positive(paperLength), DraftingReason.Range, paperLength), Fault.Unless(divisions >= 1, DraftingReason.Range, divisions))
            .Apply((_, _) => scale.ToModel(paperLength).ToUnit(unit)).As()
            .Bind(model => {
                QuantityValue widest = model.Value / divisions;
                int power = (int)double.Floor(double.Log10(widest.ToDouble()));
                return Validated(scale, UnitsNet.Length.From(Seq(5, 2, 1).Map(step => QuantityValue.FromPowerOfTen(step, power)).Find(step => step <= widest)
                    .IfNone(QuantityValue.FromPowerOfTen(1, power)), unit), divisions);
            });

    public SheetMarks Marks(StyleMetrics style) {
        UnitsNet.Length step = Scale.ToPaper(Division);
        UnitsNet.Length height = style.Height / 2;
        LineWidth line = style.Lines.Stroke(LineRole.Dimension).Width;
        return new(
            [(line, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, PaperLength, height).Outline)],
            toSeq(Enumerable.Range(0, Count + 1)).Map(at => (
                string.Create(CultureInfo.InvariantCulture, $"{(Division * at).Value}") + (at == Count ? $" {UnitsNet.Length.GetAbbreviation(Division.Unit, CultureInfo.InvariantCulture)}" : ""),
                (step * at, height + style.Height), style.Height, LabelAnchor.Center)),
            toSeq(Enumerable.Range(0, Count)).Filter(int.IsEvenInteger)
                .Map<(HatchFill, SheetBounds)>(at => (HatchFill.Tinted.Solid, new SheetBounds(step * at, UnitsNet.Length.Zero, step * (at + 1), height))));
    }
}
