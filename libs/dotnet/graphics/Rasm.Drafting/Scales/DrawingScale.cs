using Rasm.Drafting.Sheets;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using UnitsNet;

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
