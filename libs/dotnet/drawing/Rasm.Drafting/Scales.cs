using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<QuantityValue>(SkipToString = true, SkipIFormattable = true, SkipIParsable = true)]
[ValidationError<Fault<DraftingReason>>]
public sealed partial class DrawingScale {
    public (BigInteger Paper, BigInteger Model) Terms {
        get {
            (BigInteger paper, BigInteger model) = QuantityValue.Reduce(_value);
            return (paper, model);
        }
    }
    public UnitsNet.Length ToModel(UnitsNet.Length paper) => paper / _value;
    public UnitsNet.Length ToPaper(UnitsNet.Length model) => model * _value;

    [MethodShape]
    public static Fin<DrawingScale> Validated(QuantityValue ratio) => TryCreate(ratio, out DrawingScale? scale, out Fault<DraftingReason>? fault) ? scale : fault;

    public static Fin<DrawingScale> Parse(string text)
        => text.Split(':') is [var paper, var model]
            ? (Term(text, paper), Term(text, model)).Apply(static (paper, model) => QuantityValue.FromTerms(paper, model)).As().Bind(Validated)
            : Fault.Of(DraftingReason.ScaleRatio, text);

    private static Fin<BigInteger> Term(string text, string term)
        => BigInteger.TryParse(term, NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && !value.IsZero ? value : Fault.Of(DraftingReason.ScaleRatio, text);

    public override string ToString() {
        (BigInteger paper, BigInteger model) = Terms;
        return string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}");
    }

    static partial void ValidateFactoryArguments(ref Fault<DraftingReason>? validationError, ref QuantityValue value)
        => validationError = QuantityValue.IsFinite(value) && value > QuantityValue.Zero ? null : Fault.Of(DraftingReason.ScaleRatio, value);
}

public sealed partial record ScaleSeries {
    private ScaleSeries(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => (Members, Notation, Named) = (members, notation, HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale>().TryAddRange(members.Choose(member => notation(member).Map(text => (Compact(text), member)))));

    public Seq<DrawingScale> Members { get; }

    public Func<DrawingScale, Option<string>> Notation { get; }

    private HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale> Named { get; }

    public static readonly ScaleSeries Iso5455 = new((from exponent in toSeq(Range(-4, 6)) from mantissa in Seq<BigInteger>(1, 2, 5) select QuantityValue.FromPowerOfTen(mantissa, exponent)).Traverse(DrawingScale.Validated).As().ThrowIfFail(), static scale => Some(scale.ToString()));
    public static readonly ScaleSeries Architectural = Imperial(
        toSeq((from octave in toSeq(Range(0, 8)) from inches in Seq(1, 12) select UnitsNet.Length.FromInches(QuantityValue.FromTerms(inches, 1 << octave)) / UnitsNet.Length.FromFeet(1)).Order()).Traverse(DrawingScale.Validated).As().ThrowIfFail(),
        static member => member.ToPaper(UnitsNet.Length.FromFeet(1)), static _ => UnitsNet.Length.FromFeet(1));
    public static readonly ScaleSeries Engineering = Imperial(
        Seq(60, 50, 40, 30, 20, 10).Map(static feet => UnitsNet.Length.FromInches(1) / UnitsNet.Length.FromFeet(feet)).Traverse(DrawingScale.Validated).As().ThrowIfFail(),
        static _ => UnitsNet.Length.FromInches(1), static member => member.ToModel(UnitsNet.Length.FromInches(1)));

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => Fault.Unless(!members.IsEmpty, DraftingReason.NoEntries, members.Count).Map(_ => new ScaleSeries(toSeq(members.Distinct()), notation));

    public Option<DrawingScale> Read(string text) => Named.Find(Compact(text));

    private static string Compact(string text) => LooseSpace.Replace(string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)), "");

    [GeneratedRegex(@"(?<!\d) | (?!\d)", RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex LooseSpace { get; }

    public Option<DrawingScale> Nearest(double ratio, double tolerance)
        => Some(Members.Map(member => (Member: member, Error: double.Abs(double.Log(((QuantityValue)member).ToDouble() / ratio)))).MinBy(static entry => entry.Error))
            .Filter(best => tolerance is >= 0d and < double.PositiveInfinity && best.Error <= SpecialFunctions.Log1p(tolerance))
            .Map(static best => best.Member);

    private static ScaleSeries Imperial(Seq<DrawingScale> members, Func<DrawingScale, UnitsNet.Length> paper, Func<DrawingScale, UnitsNet.Length> model) {
        int denominator = (int)Euclid.LeastCommonMultiple([.. (members.Map(paper) + members.Map(model)).Map(static side => { (BigInteger _, BigInteger factor) = QuantityValue.Reduce(side.Inches); return factor; })]);
        return new(members, scale => Some((Paper: paper(scale), Model: model(scale))).Filter(sides => QuantityValue.IsInteger(sides.Paper.Inches * denominator) && QuantityValue.IsInteger(sides.Model.Inches * denominator))
            .Map(sides => $"{sides.Paper.FeetInches.ToArchitecturalString(denominator)} = {sides.Model.FeetInches.ToArchitecturalString(denominator)}"));
    }
}
