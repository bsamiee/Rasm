using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<QuantityValue>(SkipToString = true, SkipIFormattable = true, SkipIParsable = true)]
[ValidationError<DraftingReason>]
public sealed partial class DrawingScale {
    public (BigInteger Paper, BigInteger Model) Terms {
        get {
            (BigInteger paper, BigInteger model) = _value;
            return (paper, model);
        }
    }

    public UnitsNet.Length ToModel(UnitsNet.Length paper) => paper / _value;
    public UnitsNet.Length ToPaper(UnitsNet.Length model) => model * _value;
    public double PaperPerModel => _value.ToDouble();

    [MethodShape]
    public static Fin<DrawingScale> Validated(QuantityValue ratio) => TryCreate(ratio, out DrawingScale? scale, out DraftingReason? fault) ? scale : fault;

    public static Fin<DrawingScale> Between(UnitsNet.Length paper, UnitsNet.Length model)
        => DraftingConvention.Measured(paper) && DraftingConvention.Measured(model) && paper > UnitsNet.Length.Zero && model > UnitsNet.Length.Zero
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

public sealed partial record ScaleSeries {

    // --- [NOTATION]

    private ScaleSeries(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation) {
        Members = members.Strict();
        _ordered = [.. Members.Order()];
        (double Ratio, DrawingScale Scale)[] observable = [.. _ordered
            .Select(static scale => (Ratio: scale.PaperPerModel, Scale: scale))
            .Where(static member => member.Ratio is > 0d and < double.PositiveInfinity)];
        _observedRatios = [.. observable.Select(static entry => entry.Ratio)];
        _observedScales = [.. observable.Select(static entry => entry.Scale)];
        Seq<(DrawingScale Scale, Option<string> Label)> labelled = Members.Map(scale => (scale, notation(scale))).Strict();
        FrozenDictionary<DrawingScale, Option<string>> labels = labelled.ToFrozenDictionary(static entry => entry.Scale, static entry => entry.Label);
        Notation = scale => labels.TryGetValue(scale, out Option<string> label) ? label : notation(scale);
        _names = labelled.Choose(static entry => entry.Label.Map(text => (Key: Compact(text), entry.Scale)))
            .DistinctBy(static entry => entry.Key, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static entry => entry.Key, static entry => entry.Scale, StringComparer.OrdinalIgnoreCase);
    }

    public Seq<DrawingScale> Members { get; }
    public Func<DrawingScale, Option<string>> Notation { get; }
    private readonly DrawingScale[] _ordered;
    private readonly double[] _observedRatios;
    private readonly DrawingScale[] _observedScales;
    private readonly FrozenDictionary<string, DrawingScale> _names;

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => members.IsEmpty ? new DraftingReason.NoEntries(nameof(ScaleSeries)) : new ScaleSeries(members.Distinct(), notation);

    public Option<DrawingScale> Read(string text) => _names.TryGetValue(Compact(text), out DrawingScale? scale) ? scale : None;

    private static string Compact(string text) => Spacing.Replace(text, static match => match.Groups["gap"].Success ? " " : "");

    [GeneratedRegex(@"(?<=\d)(?<gap>\s+)(?=\d)|\s+", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Spacing { get; }

    public Option<DrawingScale> Fit(DrawingScale maximum)
        => System.Array.BinarySearch(_ordered, maximum) switch {
            >= 0 and var exact => _ordered[exact],
            -1 => None,
            var insertion => _ordered[~insertion - 1],
        };

    public Option<DrawingScale> Nearest(double ratio, double tolerance) {
        int index = System.Array.BinarySearch(_observedRatios, ratio) switch {
            >= 0 and var exact => exact,
            -1 => 0,
            var insertion when ~insertion == _observedRatios.Length => _observedRatios.Length - 1,
            var insertion => RelativeError(_observedRatios[~insertion - 1], ratio) <= RelativeError(_observedRatios[~insertion], ratio) ? ~insertion - 1 : ~insertion,
        };
        return ratio is > 0d and < double.PositiveInfinity && tolerance is >= 0d and < double.PositiveInfinity && _observedScales.Length > 0
            && RelativeError(_observedRatios[index], ratio) <= tolerance ? _observedScales[index] : None;
    }

    private static double RelativeError(double left, double right) => double.Abs(left - right) / double.Min(left, right);

    // --- [SCALES]

    public static readonly ScaleSeries Iso5455 = new(
        from exponent in toSeq(Range(-4, 6))
        from mantissa in Seq<BigInteger>(1, 2, 5)
        select DrawingScale.Create(QuantityValue.FromPowerOfTen(mantissa, exponent)), static scale => Some(scale.ToString()));

    public static readonly ScaleSeries Architectural = Imperial(
        from octave in toSeq(Range(0, 8))
        from inches in Seq(1, 12)
        select DrawingScale.Create(UnitsNet.Length.FromInches(QuantityValue.FromTerms(inches, 1 << octave)) / UnitsNet.Length.FromFeet(1)),
        static scale => (scale.ToPaper(UnitsNet.Length.FromFeet(1)), UnitsNet.Length.FromFeet(1)));

    public static readonly ScaleSeries Engineering = Imperial(
        Seq(60, 50, 40, 30, 20, 10).Map(static feet => DrawingScale.Create(UnitsNet.Length.FromInches(1) / UnitsNet.Length.FromFeet(feet))),
        static scale => (UnitsNet.Length.FromInches(1), scale.ToModel(UnitsNet.Length.FromInches(1))));

    private static ScaleSeries Imperial(Seq<DrawingScale> members, Func<DrawingScale, (UnitsNet.Length Paper, UnitsNet.Length Model)> measure) {
        Seq<DrawingScale> sorted = toSeq(members.Order()).Strict();
        int denominator = (int)Euclid.LeastCommonMultiple([.. sorted.Map(measure).Bind(static pair => Seq(pair.Paper, pair.Model)).Map(static side => {
            (BigInteger _, BigInteger factor) = QuantityValue.Reduce(side.Inches);
            return factor;
        })]);
        return new(sorted, scale => measure(scale) is var pair
            && QuantityValue.IsInteger(pair.Paper.Inches * denominator) && QuantityValue.IsInteger(pair.Model.Inches * denominator)
                ? $"{pair.Paper.FeetInches.ToArchitecturalString(denominator)} = {pair.Model.FeetInches.ToArchitecturalString(denominator)}"
                : None);
    }
}
