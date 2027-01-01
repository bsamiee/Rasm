using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using MathNet.Numerics;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting;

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

    public double PaperPerModel => _value.ToDouble();
    public double ModelPerPaper => QuantityValue.Inverse(_value).ToDouble();
    public bool IsFull => _value == QuantityValue.One;

    public UnitsNet.Length ToModel(UnitsNet.Length paper) => paper / _value;
    public UnitsNet.Length ToPaper(UnitsNet.Length model) => model * _value;
    public UnitsNet.Area ToModel(UnitsNet.Area paper) => paper / (_value * _value);
    public UnitsNet.Area ToPaper(UnitsNet.Area model) => model * (_value * _value);

    public DrawingScale Inverse() => new(QuantityValue.Inverse(_value));
    public DrawingScale Compose(DrawingScale other) => new(QuantityValue.Reduce(_value * other._value));
    public DrawingScale RelativeTo(DrawingScale other) => new(QuantityValue.Reduce(_value / other._value));

    public QuantityValue RelativeError(DrawingScale other)
        => QuantityValue.Abs(_value - other._value) / QuantityValue.MinMagnitude(_value, other._value);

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
        => text.AsSpan().IndexOfAny(':', '=') switch {
            >= 0 and var at when text[at] is ':' => (Term(text, text.AsSpan(..at)), Term(text, text.AsSpan((at + 1)..))).Apply(FromTerms).As().Bind(identity),
            >= 0 and var at => (FeetInches(text, text[..at]), FeetInches(text, text[(at + 1)..])).Apply(Between).As().Bind(identity),
            _ => Fault.Of(DraftingReason.Unreadable, text),
        };

    private static Fin<BigInteger> Term(string text, ReadOnlySpan<char> term)
        => BigInteger.TryParse(term.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out BigInteger value) && value.Sign > 0
            ? value
            : Fault.Of(DraftingReason.Unreadable, text);

    private static Fin<UnitsNet.Length> FeetInches(string text, string side)
        => Imperial.Match(side) is { Success: true, Groups: var groups }
            ? (Whole(groups["inches"]) + QuantityValue.FromTerms(Whole(groups["numerator"]), Whole(groups["denominator"], absent: 1))) switch {
                var inches when QuantityValue.IsFinite(inches) => UnitsNet.Length.FromFeetInches(Whole(groups["feet"]), inches),
                _ => Fault.Of(DraftingReason.Unreadable, text),
            }
            : Fault.Of(DraftingReason.Unreadable, text);

    private static BigInteger Whole(Group digits, int absent = 0) => digits.Success ? BigInteger.Parse(digits.ValueSpan, NumberStyles.None, CultureInfo.InvariantCulture) : absent;

    [GeneratedRegex("""^\s*(?=.*[0-9])(?:(?<feet>[0-9]+)\s*'\s*-?\s*)?(?:(?:(?<inches>[0-9]+)(?:\s+(?<numerator>[0-9]+)/(?<denominator>[0-9]+))?|(?<numerator>[0-9]+)/(?<denominator>[0-9]+))\s*")?\s*$""",
        RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Imperial { get; }

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Terms.Paper}:{Terms.Model}");

    static partial void ValidateFactoryArguments(ref Fault<DraftingReason>? validationError, ref QuantityValue value)
        => (validationError, value) = QuantityValue.IsFinite(value) && value > QuantityValue.Zero
            ? (null, QuantityValue.Reduce(value))
            : (Fault.Of(DraftingReason.Range, value), value);
}

public sealed partial record ScaleSeries {
    public static readonly ScaleSeries Iso5455 = new(
        from exponent in toSeq(Range(-4, 6))
        from mantissa in Seq<BigInteger>(1, 2, 5)
        select DrawingScale.Create(QuantityValue.FromPowerOfTen(mantissa, exponent)), static scale => Some(scale.ToString())) { Source = Publication.Iso5455.At("5") };

    public static readonly ScaleSeries Architectural = Imperial(
        from octave in toSeq(Range(0, 8))
        from inches in Seq(1, 12)
        select DrawingScale.Create(UnitsNet.Length.FromInches(QuantityValue.FromTerms(inches, 1 << octave)) / UnitsNet.Length.FromFeet(1)),
        static scale => (scale.ToPaper(UnitsNet.Length.FromFeet(1)), UnitsNet.Length.FromFeet(1)));

    public static readonly ScaleSeries Engineering = Imperial(
        Seq(60, 50, 40, 30, 20, 10).Map(static feet => DrawingScale.Create(UnitsNet.Length.FromInches(1) / UnitsNet.Length.FromFeet(feet))),
        static scale => (UnitsNet.Length.FromInches(1), scale.ToModel(UnitsNet.Length.FromInches(1))));

    private readonly Map<DrawingScale, Option<string>> _labels;
    private readonly HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale> _names;

    public Seq<DrawingScale> Members { get; }
    public Option<Clause> Source { get; private init; }
    public Func<DrawingScale, Option<string>> Notation { get; }

    private ScaleSeries(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation, HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale> aliases = default) {
        Members = members.Distinct().Strict();
        _labels = toMap(Members.Map(scale => (scale, notation(scale))));
        Notation = scale => _labels.Find(scale).IfNone(() => notation(scale));
        Smallest = _labels.Min.Map(static pair => pair.Key).IfNone(Members[0]);
        Largest = _labels.Max.Map(static pair => pair.Key).IfNone(Members[0]);
        _names = HashMap<EqStringOrdinalIgnoreCase, string, DrawingScale>()
            .TryAddRange(Members.Choose(scale => _labels[scale].Map(text => (Compact(text), scale))))
            .Union(aliases, static (_, label, _) => label);
    }

    public DrawingScale Smallest { get; }
    public DrawingScale Largest { get; }

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>>? notation = null)
        => Fault.Unless(!members.IsEmpty, DraftingReason.Empty, nameof(Members)).Map(_ => new ScaleSeries(members, notation ?? (static scale => Some(scale.ToString()))));

    public ScaleSeries Combine(ScaleSeries other)
        => new(Members + other.Members,
            scale => _labels.Find(scale).Flatten() || other.Notation(scale) || Notation(scale),
            _names.Union(other._names, static (_, first, _) => first));

    public Fin<ScaleSeries> LimitedTo(DrawingScale maximum)
        => maximum >= Largest ? this
            : maximum < Smallest ? Fault.Of(DraftingReason.Empty, nameof(Members))
            : new ScaleSeries(Members.Filter(scale => scale <= maximum), Notation, _names.Filter(scale => scale <= maximum)) { Source = Source };

    public Option<DrawingScale> Read(string text)
        => _names.Find(Compact(text)) || DrawingScale.Parse(text).ToOption().Filter(_labels.ContainsKey);

    private static string Compact(string text) => Spacing.Replace(text, static match => match.Groups["gap"].Success ? " " : "");

    [GeneratedRegex(@"(?<=\d)(?<gap>\s+)(?=\d)|\s+", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Spacing { get; }

    public Option<DrawingScale> Fit(DrawingScale maximum) => _labels.FindExactOrPredecessor(maximum).Map(static pair => pair.Key);

    public Option<DrawingScale> Fit(UnitsNet.Length paper, UnitsNet.Length model) => DrawingScale.Between(paper, model).ToOption().Bind(Fit);

    public Option<DrawingScale> Fit((UnitsNet.Length Width, UnitsNet.Length Height) paper, (UnitsNet.Length Width, UnitsNet.Length Height) model)
        => Seq((Paper: paper.Width, Model: model.Width), (Paper: paper.Height, Model: model.Height)) is var axes
            && axes.ForAll(static axis => SheetBounds.Measured(axis.Paper) && SheetBounds.Measured(axis.Model))
                ? axes.Filter(static axis => axis.Model != UnitsNet.Length.Zero)
                    .Traverse(static axis => DrawingScale.Between(axis.Paper, axis.Model).ToOption()).As()
                    .Bind(limits => Fit(limits.Min(Largest)))
                : None;

    public Option<DrawingScale> Ceiling(DrawingScale minimum) => _labels.FindExactOrSuccessor(minimum).Map(static pair => pair.Key);

    public Option<DrawingScale> Nearest(DrawingScale target, QuantityValue tolerance)
        => QuantityValue.IsFinite(tolerance) && tolerance >= QuantityValue.Zero
            ? Optional((Fit(target).ToSeq() + Ceiling(target).ToSeq()).MinBy(target.RelativeError)).Filter(scale => target.RelativeError(scale) <= tolerance)
            : None;

    public bool Equals([NotNullWhen(true)] ScaleSeries? other)
        => other is not null && (ReferenceEquals(this, other) || (_labels.Equals(other._labels) && _names.Equals(other._names)));

    public override int GetHashCode() => _labels.GetHashCode();

    private static ScaleSeries Imperial(Seq<DrawingScale> members, Func<DrawingScale, (UnitsNet.Length Paper, UnitsNet.Length Model)> measure) {
        Seq<DrawingScale> sorted = toSeq(members.Order()).Strict();
        int denominator = (int)Euclid.LeastCommonMultiple([.. sorted.Map(measure).Bind(static pair => Seq(pair.Paper, pair.Model)).Map(static side => {
            (BigInteger _, BigInteger factor) = QuantityValue.Reduce(side.Inches);
            return factor;
        })]);
        return new(sorted, scale => measure(scale) switch {
            var pair when QuantityValue.IsInteger(pair.Paper.Inches * denominator) && QuantityValue.IsInteger(pair.Model.Inches * denominator)
                => $"{pair.Paper.FeetInches.ToArchitecturalString(denominator)} = {pair.Model.FeetInches.ToArchitecturalString(denominator)}",
            _ => None,
        }) { Source = Publication.Ncs.At("UDS 4.2, Commonly Used Scales") };
    }
}
