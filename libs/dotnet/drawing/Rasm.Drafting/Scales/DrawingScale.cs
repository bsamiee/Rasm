using Rasm.Drafting.Sheets;
using System.Globalization;
using System.Numerics;
using UnitsNet;

namespace Rasm.Drafting.Scales;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<QuantityValue>(SkipToString = true, SkipIFormattable = true, SkipIParsable = true)]
[ValidationError<DraftingReason>]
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
    public bool IsReduction => _value < QuantityValue.One;
    public bool IsEnlargement => _value > QuantityValue.One;

    public DrawingScale Inverse() => new(QuantityValue.Inverse(_value));
    public DrawingScale Compose(DrawingScale other) => new(QuantityValue.Reduce(_value * other._value));
    public DrawingScale RelativeTo(DrawingScale other) => new(QuantityValue.Reduce(_value / other._value));
    public QuantityValue RelativeError(DrawingScale other)
        => QuantityValue.Abs(_value - other._value) / (_value <= other._value ? _value : other._value);

    internal DrawingScale ClosestBetween(DrawingScale lower, DrawingScale upper)
        => _value * _value <= lower._value * upper._value ? lower : upper;

    [MethodShape]
    public static Fin<DrawingScale> Validated(QuantityValue ratio) => TryCreate(ratio, out DrawingScale? scale, out DraftingReason? fault) ? scale : fault;

    public static Fin<DrawingScale> FromTerms(BigInteger paper, BigInteger model)
        => paper > 0 && model > 0
            ? new DrawingScale(QuantityValue.Reduce(QuantityValue.FromTerms(paper, model)))
            : new DraftingReason.ScaleTerms(string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}"));

    public static Fin<DrawingScale> Between(UnitsNet.Length paper, UnitsNet.Length model)
        => DraftingConvention.Positive(paper) && DraftingConvention.Positive(model)
            ? Validated(paper / model)
            : new DraftingReason.ScaleLengths(paper, model);

    public static Fin<DrawingScale> Observed(double paperPerModel)
        => paperPerModel is > 0d and < double.PositiveInfinity
            ? Validated(paperPerModel < 1d && 1d / paperPerModel is var inverse && double.IsFinite(inverse)
                ? QuantityValue.Inverse(QuantityValue.FromDoubleRounded(inverse))
                : QuantityValue.FromDoubleRounded(paperPerModel))
            : Validated(paperPerModel);

    public static Fin<DrawingScale> Parse(ReadOnlySpan<char> text) {
        Span<System.Range> terms = stackalloc System.Range[3];
        return text.Split(terms, ':') is 2
            ? (Term(text, terms, 0), Term(text, terms, 1))
                .Apply(static (paper, model) => new DrawingScale(QuantityValue.Reduce(QuantityValue.FromTerms(paper, model)))).As()
            : new DraftingReason.ScaleTerms(text.ToString());
    }

    private static Fin<BigInteger> Term(ReadOnlySpan<char> text, ReadOnlySpan<System.Range> terms, int index)
        => BigInteger.TryParse(text[terms[index]].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && value.Sign > 0
            ? value
            : new DraftingReason.ScaleTerms(text.ToString(), index);

    public override string ToString() {
        (BigInteger paper, BigInteger model) = Terms;
        return string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}");
    }

    static partial void ValidateFactoryArguments(ref DraftingReason? validationError, ref QuantityValue value)
        => (validationError, value) = QuantityValue.IsFinite(value) && value > QuantityValue.Zero
            ? (null, QuantityValue.Reduce(value))
            : (new DraftingReason.ScaleRatio(value), value);
}
