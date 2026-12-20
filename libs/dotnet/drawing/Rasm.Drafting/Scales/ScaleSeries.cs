using Rasm.Drafting.Sheets;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Text.RegularExpressions;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Drafting.Scales;

// --- [MODELS] --------------------------------------------------------------------------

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
        => Bracket(maximum).Below is >= 0 and var index ? _ordered[index] : None;

    public Option<DrawingScale> Fit(UnitsNet.Length paper, UnitsNet.Length model) => DrawingScale.Between(paper, model).ToOption().Bind(Fit);

    public Option<DrawingScale> Fit((UnitsNet.Length Width, UnitsNet.Length Height) paper, (UnitsNet.Length Width, UnitsNet.Length Height) model)
        => Seq((Paper: paper.Width, Model: model.Width), (Paper: paper.Height, Model: model.Height)) is var axes
            && axes.ForAll(static axis => DraftingConvention.Measured(axis.Paper) && DraftingConvention.Measured(axis.Model))
                ? axes.Filter(static axis => axis.Model != UnitsNet.Length.Zero)
                    .Traverse(static axis => DrawingScale.Between(axis.Paper, axis.Model).ToOption()).As()
                    .Bind(limits => Fit(limits.Fold(Largest, static (held, limit) => held <= limit ? held : limit)))
                : None;

    public Option<DrawingScale> Ceiling(DrawingScale minimum)
        => Bracket(minimum).Above is var index && index < _ordered.Length ? _ordered[index] : None;

    public Option<DrawingScale> Nearest(DrawingScale target, QuantityValue tolerance)
        => QuantityValue.IsFinite(tolerance) && tolerance >= QuantityValue.Zero
            ? Some(Bracket(target) switch {
                ( < 0, _) => Smallest,
                (_, var above) when above == _ordered.Length => Largest,
                (var below, var above) => target.ClosestBetween(_ordered[below], _ordered[above]),
            }).Filter(scale => target.RelativeError(scale) <= tolerance)
            : None;

    private (int Below, int Above) Bracket(DrawingScale target) => _ordered.AsSpan().BinarySearch(target) switch {
        >= 0 and var exact => (exact, exact),
        var insertion => (~insertion - 1, ~insertion),
    };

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
