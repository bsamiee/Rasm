using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using MathNet.Numerics;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using UnitsNet;
using UnitsNet.Units;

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

    public DrawingMarks Marks(StyleMetrics style) {
        UnitsNet.Length step = Scale.ToPaper(Division);
        UnitsNet.Length height = style.Height / 2;
        return new(
            [(style.Lines.Stroke(LineRole.Dimension), new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, PaperLength, height).Outline)],
            toSeq(Enumerable.Range(0, Count + 1)).Map(at => (
                string.Create(CultureInfo.InvariantCulture, $"{(Division * at).Value}") + (at == Count ? $" {UnitsNet.Length.GetAbbreviation(Division.Unit, CultureInfo.InvariantCulture)}" : ""),
                (step * at, height + style.Height), style.Height, LabelAnchor.Center)),
            toSeq(Enumerable.Range(0, Count)).Filter(int.IsEvenInteger)
                .Map<(HatchFill, Seq<(UnitsNet.Length X, UnitsNet.Length Y)>)>(at => (HatchFill.Tinted.Solid, new SheetBounds(step * at, UnitsNet.Length.Zero, step * (at + 1), height).Outline)));
    }
}

public sealed partial record ScaleSeries {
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
    public Option<Clause> Source { get; private init; }
    public Func<DrawingScale, Option<string>> Notation { get; }
    public DrawingScale Smallest => _ordered[0];
    public DrawingScale Largest => _ordered[^1];
    private readonly DrawingScale[] _ordered;
    private readonly FrozenDictionary<string, DrawingScale> _names;
    private readonly int _hashCode;

    [MethodShape]
    public static Fin<ScaleSeries> Validated(Seq<DrawingScale> members, Func<DrawingScale, Option<string>>? notation = null)
        => Fault.Unless(!members.IsEmpty, DraftingReason.Empty, nameof(Members)).Map(_ => new ScaleSeries(members, notation ?? (static scale => Some(scale.ToString()))));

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
            && axes.ForAll(static axis => SheetBounds.Measured(axis.Paper) && SheetBounds.Measured(axis.Model))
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

    public bool Equals([NotNullWhen(true)] ScaleSeries? other)
        => other is not null && (ReferenceEquals(this, other)
            || (_ordered.AsSpan().SequenceEqual(other._ordered) && Members.ForAll(scale => Notation(scale) == other.Notation(scale))
                && _names.Count == other._names.Count && _names.All(entry => other._names.TryGetValue(entry.Key, out DrawingScale? scale) && scale == entry.Value)));

    public override int GetHashCode() => _hashCode;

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
