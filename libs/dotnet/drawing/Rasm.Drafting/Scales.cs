using System.Diagnostics.CodeAnalysis;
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

public sealed partial record ScaleSeries {

    // --- [NOTATION]

    private ScaleSeries(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation, Seq<(string Key, DrawingScale Scale)> aliases = default) {
        Members = members.Distinct().Strict();
        _ordered = [.. Members.Order()];
        Seq<(DrawingScale Scale, Option<string> Label)> labelled = Members.Map(scale => (scale, notation(scale))).Strict();
        FrozenDictionary<DrawingScale, Option<string>> labels = labelled.ToFrozenDictionary(static entry => entry.Scale, static entry => entry.Label);
        Notation = scale => labels.TryGetValue(scale, out Option<string> label) ? label : notation(scale);
        _names = (labelled.Choose(static entry => entry.Label.Map(text => (Key: Compact(text), entry.Scale))) + aliases)
            .DistinctBy(static entry => entry.Key, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static entry => entry.Key, static entry => entry.Scale, StringComparer.OrdinalIgnoreCase);
        _hashCode = _ordered.Aggregate(0, static (hash, scale) => HashCode.Combine(hash, scale));
    }

    public Seq<DrawingScale> Members { get; }
    public Func<DrawingScale, Option<string>> Notation { get; }
    public DrawingScale Smallest => _ordered[0];
    public DrawingScale Largest => _ordered[^1];
    private readonly DrawingScale[] _ordered;
    private readonly FrozenDictionary<string, DrawingScale> _names;
    private readonly int _hashCode;

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>> notation)
        => members.IsEmpty ? new DraftingReason.NoEntries(nameof(ScaleSeries)) : new ScaleSeries(members, notation);

    public ScaleSeries Combine(ScaleSeries other)
        => new(Members + other.Members,
            scale => (_ordered.AsSpan().BinarySearch(scale) >= 0 ? Notation(scale) : None) || other.Notation(scale) || Notation(scale),
            toSeq(_names.Concat(other._names).Select(static entry => (entry.Key, entry.Value))));

    public Option<DrawingScale> Read(string text)
        => _names.TryGetValue(Compact(text), out DrawingScale? scale)
            ? scale
            : DrawingScale.Parse(text).ToOption().Filter(candidate => _ordered.AsSpan().BinarySearch(candidate) >= 0);

    private static string Compact(string text) => Spacing.Replace(text, static match => match.Groups["gap"].Success ? " " : "");

    [GeneratedRegex(@"(?<=\d)(?<gap>\s+)(?=\d)|\s+", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Spacing { get; }

    public Option<DrawingScale> Fit(DrawingScale maximum)
        => _ordered.AsSpan().BinarySearch(maximum) switch {
            >= 0 and var exact => _ordered[exact],
            -1 => None,
            var insertion => _ordered[~insertion - 1],
        };

    public Option<DrawingScale> Fit(UnitsNet.Length paper, UnitsNet.Length model) => DrawingScale.Between(paper, model).ToOption().Bind(Fit);

    public Option<DrawingScale> Fit((UnitsNet.Length Width, UnitsNet.Length Height) paper, (UnitsNet.Length Width, UnitsNet.Length Height) model)
        => (DraftingConvention.Measured(paper.Width) && DraftingConvention.Measured(paper.Height)
                && DraftingConvention.Measured(model.Width) && DraftingConvention.Measured(model.Height), model)
            switch {
                (false, _) => None,
                (true, var span) when span.Width == UnitsNet.Length.Zero && span.Height == UnitsNet.Length.Zero => Largest,
                (true, var span) when span.Width == UnitsNet.Length.Zero => Fit(paper.Height, span.Height),
                (true, var span) when span.Height == UnitsNet.Length.Zero => Fit(paper.Width, span.Width),
                (true, var span) =>
                    (DrawingScale.Between(paper.Width, span.Width).ToOption(), DrawingScale.Between(paper.Height, span.Height).ToOption())
                    .Apply(static (horizontal, vertical) => horizontal <= vertical ? horizontal : vertical).As()
                    .Bind(Fit),
            };

    public Option<DrawingScale> Ceiling(DrawingScale minimum)
        => _ordered.AsSpan().BinarySearch(minimum) switch {
            >= 0 and var exact => _ordered[exact],
            var insertion when ~insertion == _ordered.Length => None,
            var insertion => _ordered[~insertion],
        };

    public Option<DrawingScale> Nearest(DrawingScale target, QuantityValue tolerance)
        => QuantityValue.IsFinite(tolerance) && tolerance >= QuantityValue.Zero
            ? Some(_ordered.AsSpan().BinarySearch(target) switch {
                >= 0 and var exact => _ordered[exact],
                -1 => Smallest,
                var insertion when ~insertion == _ordered.Length => Largest,
                var insertion => target.ClosestBetween(_ordered[~insertion - 1], _ordered[~insertion]),
            }).Filter(scale => target.RelativeError(scale) <= tolerance)
            : None;

    public Option<DrawingScale> Nearest(double ratio, double tolerance)
        => DrawingScale.Observed(ratio).ToOption().Bind(target => Nearest(target, tolerance));

    public bool Equals([NotNullWhen(true)] ScaleSeries? other)
        => other is not null && (ReferenceEquals(this, other)
            || (_ordered.AsSpan().SequenceEqual(other._ordered) && Members.ForAll(scale => Notation(scale) == other.Notation(scale))
                && _names.Count == other._names.Count && _names.All(entry => other._names.TryGetValue(entry.Key, out DrawingScale? scale) && scale == entry.Value)));

    public override int GetHashCode() => _hashCode;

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
        return new(sorted, scale => measure(scale) switch {
            var pair when QuantityValue.IsInteger(pair.Paper.Inches * denominator) && QuantityValue.IsInteger(pair.Model.Inches * denominator)
                => $"{pair.Paper.FeetInches.ToArchitecturalString(denominator)} = {pair.Model.FeetInches.ToArchitecturalString(denominator)}",
            _ => None,
        });
    }
}
