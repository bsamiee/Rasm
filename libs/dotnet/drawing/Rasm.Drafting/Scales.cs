using System.Globalization;
using System.Numerics;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<QuantityValue>(SkipFactoryMethods = true, SkipToString = true, SkipIFormattable = true)]
public sealed partial class DrawingScale {
    public (BigInteger Paper, BigInteger Model) Terms => QuantityValue.Reduce(_value) switch { var (paper, model) => (paper, model) };
    public UnitsNet.Length ToModel(UnitsNet.Length paper) => paper / _value;
    public UnitsNet.Length ToPaper(UnitsNet.Length model) => model * _value;

    public static Fin<DrawingScale> Validated(QuantityValue ratio)
        => Fault.Unless(QuantityValue.IsFinite(ratio) && ratio > QuantityValue.Zero, DraftingReason.ScaleRatio, ratio).Map(_ => new DrawingScale(ratio));

    public static Fin<DrawingScale> Parse(string text)
        => text.Split(':') is [var paper, var model]
            ? (Term(text, paper), Term(text, model)).Apply(static (paper, model) => QuantityValue.FromTerms(paper, model)).As().Bind(Validated)
            : Fault.Of(DraftingReason.ScaleRatio, text);

    private static Fin<BigInteger> Term(string text, string term)
        => BigInteger.TryParse(term, NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && !value.IsZero ? value : Fault.Of(DraftingReason.ScaleRatio, text);

    public override string ToString() => Terms switch { var (paper, model) => string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}") };
}

public sealed class ScaleSeries {
    private readonly Seq<(DrawingScale Member, double Logarithm)> _logarithms;
    private readonly Lazy<FrozenDictionary<string, DrawingScale>> _notations;

    private ScaleSeries(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation) {
        (Members, Notation) = (members, notation);
        _logarithms = members.Map(static member => (member, double.Log(((QuantityValue)member).ToDouble()))).Strict();
        _notations = new(() => members.Choose(member => notation(member).Map(text => (Text: text, Member: member)))
            .DistinctBy(static row => row.Text, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static row => row.Text, static row => row.Member, StringComparer.OrdinalIgnoreCase));
    }

    public Seq<DrawingScale> Members { get; }

    public Func<DrawingScale, Option<string>> Notation { get; }

    public static readonly ScaleSeries Iso5455 = new((from exponent in toSeq(Range(-4, 6)) from mantissa in Seq<BigInteger>(1, 2, 5) select QuantityValue.FromPowerOfTen(mantissa, exponent)).Traverse(DrawingScale.Validated).As().ThrowIfFail(), static scale => Some(scale.ToString()));
    public static readonly ScaleSeries Architectural = Imperial(
        toSeq((from octave in toSeq(Range(0, 8)) from inches in Seq(1, 12) select UnitsNet.Length.FromInches(QuantityValue.FromTerms(inches, 1 << octave)) / UnitsNet.Length.FromFeet(1)).Order()).Traverse(DrawingScale.Validated).As().ThrowIfFail(),
        static member => member.ToPaper(UnitsNet.Length.FromFeet(1)), static _ => UnitsNet.Length.FromFeet(1));
    public static readonly ScaleSeries Engineering = Imperial(
        Seq(60, 50, 40, 30, 20, 10).Map(static feet => UnitsNet.Length.FromInches(1) / UnitsNet.Length.FromFeet(feet)).Traverse(DrawingScale.Validated).As().ThrowIfFail(),
        static _ => UnitsNet.Length.FromInches(1), static member => member.ToModel(UnitsNet.Length.FromInches(1)));

    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => Fault.Unless(!members.IsEmpty, DraftingReason.Repeated, members.Count).Map(_ => new ScaleSeries(toSeq(members.Distinct()), notation));

    public Option<DrawingScale> Read(string text)
        => _notations.Value.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue(text.AsSpan().Trim(), out DrawingScale? member) ? Some(member) : None;

    public Option<DrawingScale> Nearest(double ratio, double tolerance)
        => from target in Some(double.Log(ratio))
           where double.IsFinite(target)
           from limit in Some(double.LogP1(tolerance))
           where double.IsFinite(limit) && limit >= 0d
           let best = _logarithms.MinBy(entry => double.Abs(entry.Logarithm - target))
           where double.Abs(best.Logarithm - target) <= limit
           select best.Member;

    private static ScaleSeries Imperial(Seq<DrawingScale> members, Func<DrawingScale, UnitsNet.Length> paper, Func<DrawingScale, UnitsNet.Length> model)
        => (int)Euclid.LeastCommonMultiple([.. (members.Map(paper) + members.Map(model)).Map(static side => QuantityValue.Reduce(side.Inches) switch { var (_, denominator) => denominator })]) switch {
            var denominator => new(members, scale => Some((Paper: paper(scale), Model: model(scale))).Filter(sides => QuantityValue.IsInteger(sides.Paper.Inches * denominator) && QuantityValue.IsInteger(sides.Model.Inches * denominator))
                .Map(sides => $"{sides.Paper.FeetInches.ToArchitecturalString(denominator)} = {sides.Model.FeetInches.ToArchitecturalString(denominator)}")),
        };
}
