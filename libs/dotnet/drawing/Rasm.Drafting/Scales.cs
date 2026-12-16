using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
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

    [MethodShape]
    public static Fin<DrawingScale> Validated(QuantityValue ratio) => TryCreate(ratio, out DrawingScale? scale, out DraftingReason? fault) ? scale : fault;

    public static Fin<DrawingScale> Parse(ReadOnlySpan<char> text) {
        Span<System.Range> terms = stackalloc System.Range[3];
        return text.Split(terms, ':') is 2
            ? (Term(text, terms, 0), Term(text, terms, 1)).Apply(static (paper, model) => QuantityValue.FromTerms(paper, model)).As().Bind(Validated)
            : new DraftingReason.ScaleTerms(text.ToString());
    }

    private static Fin<BigInteger> Term(ReadOnlySpan<char> text, ReadOnlySpan<System.Range> terms, int index)
        => BigInteger.TryParse(text[terms[index]], NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && value.Sign > 0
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
        _ratios = Members.Map(static scale => (scale, ((QuantityValue)scale).ToDouble())).Strict();
        HashMap<DrawingScale, Option<string>> labels = toHashMap(Members.Map(scale => (scale, notation(scale))));
        Notation = scale => labels.Find(scale).IfNone(() => notation(scale));
        _names = HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale>().TryAddRange(Members.Choose(scale => labels[scale].Map(text => (Compact(text), scale))));
    }

    public Seq<DrawingScale> Members { get; }
    public Func<DrawingScale, Option<string>> Notation { get; }
    private readonly Seq<(DrawingScale Scale, double Ratio)> _ratios;
    private readonly HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale> _names;

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => members.IsEmpty ? new DraftingReason.NoEntries(nameof(ScaleSeries)) : new ScaleSeries(members.Distinct(), notation);

    public Option<DrawingScale> Read(string text) => _names.Find(Compact(text));

    private static string Compact(string text) => Spacing.Replace(text, static match => match.Groups[1].Success ? " " : "");

    [GeneratedRegex(@"(?<=\d)(\s+)(?=\d)|\s+", RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Spacing { get; }

    public Option<DrawingScale> Nearest(double ratio, double tolerance)
        => ratio is > 0d and < double.PositiveInfinity && tolerance is >= 0d and < double.PositiveInfinity
            ? Some(_ratios.Map(entry => (entry.Scale, Error: double.Abs(entry.Ratio - ratio) / double.Min(entry.Ratio, ratio))).MinBy(static entry => entry.Error))
                .Filter(best => best.Error <= tolerance).Map(static best => best.Scale)
            : None;

    // --- [SCALES]

    public static readonly ScaleSeries Iso5455 = new(
        from exponent in toSeq(Range(-4, 6))
        from mantissa in Seq<BigInteger>(1, 2, 5)
        select DrawingScale.Create(QuantityValue.FromPowerOfTen(mantissa, exponent)), static scale => Some(scale.ToString()));

    public static readonly ScaleSeries Architectural = Imperial(
        from octave in toSeq(Range(0, 8))
        from inches in Seq(1, 12)
        select (UnitsNet.Length.FromInches(QuantityValue.FromTerms(inches, 1 << octave)), UnitsNet.Length.FromFeet(1)),
        static scale => (scale.ToPaper(UnitsNet.Length.FromFeet(1)), UnitsNet.Length.FromFeet(1)));

    public static readonly ScaleSeries Engineering = Imperial(
        Seq(60, 50, 40, 30, 20, 10).Map(static feet => (UnitsNet.Length.FromInches(1), UnitsNet.Length.FromFeet(feet))),
        static scale => (UnitsNet.Length.FromInches(1), scale.ToModel(UnitsNet.Length.FromInches(1))));

    private static ScaleSeries Imperial(Seq<(UnitsNet.Length Paper, UnitsNet.Length Model)> lengths, Func<DrawingScale, (UnitsNet.Length Paper, UnitsNet.Length Model)> measure) {
        Seq<(UnitsNet.Length Paper, UnitsNet.Length Model)> pairs = lengths.Strict();
        int denominator = (int)Euclid.LeastCommonMultiple([.. pairs.Bind(static pair => Seq(pair.Paper, pair.Model)).Map(static side => {
            (BigInteger _, BigInteger factor) = QuantityValue.Reduce(side.Inches);
            return factor;
        })]);
        return new(toSeq(pairs.Select(static pair => DrawingScale.Create(pair.Paper / pair.Model)).OrderBy(static scale => (QuantityValue)scale)),
            scale => Some(measure(scale))
                .Filter(pair => QuantityValue.IsInteger(pair.Paper.Inches * denominator) && QuantityValue.IsInteger(pair.Model.Inches * denominator))
                .Map(pair => $"{pair.Paper.FeetInches.ToArchitecturalString(denominator)} = {pair.Model.FeetInches.ToArchitecturalString(denominator)}"));
    }
}
