using System.Globalization;
using NodaTime.Text;
using Rasm.UI.Typography;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Notation {
    internal Option<UnitInfo> UnitInfo
        => this switch {
            Angle { Unit: var unit } => Registered(UnitKey.ForUnit(unit)),
            Physical { Unit: var unit } => Registered(unit),
            Spatial { Power: 1 } => UnitsNet.Length.Info.BaseUnitInfo,
            Spatial { Power: 2 } => UnitsNet.Area.Info.BaseUnitInfo,
            Spatial { Power: 3 } => Volume.Info.BaseUnitInfo,
            Spatial or Number or Time => None,
        };

    private static Option<UnitInfo> Registered(UnitKey unit) => UnitsNetSetup.Default.Quantities.TryGetUnitInfo(unit, out UnitInfo? info) ? Some(info) : None;

    internal double Raised(double factor)
        => this switch {
            Spatial { Power: var power } => double.Pow(factor, power),
            Number or Angle or Time or Physical => 1d,
        };

    internal Notation Stepped(double step) {
        if (this is Time or Spatial { Places.IsSome: true } or Angle { Places.IsSome: true } or Physical { Places.IsSome: true }
            || step is not (> 0d and < double.PositiveInfinity)) return this;
        double shown = UnitInfo.Map(info => info.ConversionFromBase switch {
            { Exponent: 1, NestedFunction: null, Coefficient: var slope } => (slope * step).ToDouble(),
            var conversion => conversion.Evaluate(step).ToDouble(),
        }).IfNone(step);
        return toSeq(Range(0, 16)).Find(places => (float)double.Round(shown, places, MidpointRounding.ToEven) == (float)shown)
            .Map(places => this switch {
                Number number => number with { Decimals = places },
                Spatial spatial => spatial with { Places = places },
                Angle angle => angle with { Places = places },
                Physical unit => unit with { Places = places },
                Time => this,
            }).IfNone(this);
    }

    public sealed record Number(int Decimals = 2) : Notation {
        public bool Signed { get; init; }
        public string Suffix { get; init; } = "";
    }

    public sealed record Spatial(int Power = 1) : Notation {
        public Option<int> Places { get; init; }
    }

    public sealed record Angle(AngleUnit Unit = AngleUnit.Degree) : Notation {
        public Option<int> Places { get; init; }
    }

    public sealed record Time(NodaTime.Duration Smallest) : Notation;

    public sealed record Physical(UnitKey Unit) : Notation {
        public Option<int> Places { get; init; }
    }
}

public sealed record QuantityFormat(CultureInfo Culture) {
    public Func<Notation, double, Option<(string Figure, Option<string> Unit)>> Written { get; init; } = static (_, _) => None;
    public Func<Notation, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    private double SpatialFactor { get; init; } = 1d;

    public QuantityFormat Rescaled(double factor) => factor is 1d ? this : this with { SpatialFactor = SpatialFactor * factor };

    private static readonly Func<CultureInfo, DurationPattern> s_time = memo<CultureInfo, DurationPattern>(static culture => DurationPattern.Create("-H:mm:ss.FFFFFFFFF", culture));

    public string Write(Notation notation, double value) {
        (string figure, Option<string> unit) = Parts(notation, value);
        return unit.Fold(figure, static (text, held) => string.Join(' ', text, held));
    }

    internal string Write(Notation notation, Seq<double> values)
        => Culture.TextInfo.Listed(values.Map(value => Write(notation, value)));

    public (string Figure, Option<string> Unit) Parts(Notation notation, double value) {
        double amount = value / notation.Raised(SpatialFactor);
        return Written(notation, amount).IfNone(() => notation switch {
            Notation.Number number => (string.Concat(number.Signed && amount > 0d ? Culture.NumberFormat.PositiveSign : "", Figure(amount, number.Decimals), number.Suffix), None),
            Notation.Time { Smallest: var smallest } => (s_time(Culture).Format(Rounded(NodaTime.Duration.FromSeconds(amount), smallest)), None),
            Notation.Spatial { Places: var places } => Labeled(notation, amount, places),
            Notation.Angle { Places: var places } => Labeled(notation, amount, places),
            Notation.Physical { Places: var places } => Labeled(notation, amount, places),
        });
    }

    public Fin<double> Read(Notation notation, double whole, string text) {
        string held = text.Trim();
        string percent = Culture.NumberFormat.PercentSymbol;
        double factor = notation.Raised(SpatialFactor);
        string expression = notation is Notation.Number { Suffix.Length: > 0, Suffix: var suffix } && held.EndsWith(suffix, StringComparison.Ordinal)
            ? held[..^suffix.Length].TrimEnd() : held;
        Option<UnitInfo> unit = notation.UnitInfo;
        Option<double> measured = unit.Bind(info => Quantity.TryParse(Culture, info.QuantityInfo.QuantityType, held, out IQuantity? parsed)
            ? Some(UnitConverter.Default.ConvertValue(parsed.Value, parsed.UnitKey, info.QuantityInfo.BaseUnitInfo.UnitKey).ToDouble()) : None);
        Option<double> relative = percent.Length > 0 && held.EndsWith(percent, StringComparison.Ordinal)
            ? measured || Evaluated(held[..^percent.Length]).Map(value => whole / factor * value * Scale.Percent.Step) : None;
        Option<double> elapsed = notation is Notation.Time && s_time(Culture).Parse(held).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span)
            ? Some(span.TotalSeconds) : None;
        return (relative || elapsed).Map(Fin.Succ).IfNone(() => {
            Option<Fin<double>> hosted = Parsed(notation, expression);
            return hosted.Match(
                Some: result => notation is Notation.Number ? result.BindFail(_ => Evaluated(expression).ToFin(Fault.Of(UIReason.Unreadable, text))) : result,
                None: () => (measured || Evaluated(expression).Map(number => unit.Map(info => UnitConverter.Default.ConvertValue(number,
                    info.UnitKey, info.QuantityInfo.BaseUnitInfo.UnitKey).ToDouble()).IfNone(number))).ToFin(Fault.Of(UIReason.Unreadable, text)));
        }).Map(value => value * factor)
            .Bind<double>(value => double.IsFinite(value) ? value : Fault.Of(UIReason.Range, text));
    }

    internal Fin<Seq<double>> Read(Scale scale, Seq<double> current, string text) {
        Seq<string> parts = current.Count is 1 ? [text.Trim()] : toSeq(text.Split(Culture.TextInfo.ListSeparator, StringSplitOptions.TrimEntries));
        if (parts.Count != current.Count) return Fault.Of(UIReason.Unreadable, text);

        Option<double> whole = scale.Whole;
        bool spans = whole.IsNone && !scale.Endless;
        Notation notation = scale.Notation;
        string percent = Culture.NumberFormat.PercentSymbol;
        return parts.Zip(current).Traverse(part => spans && part.First.EndsWith(percent, StringComparison.Ordinal)
            ? Read(Scale.Free.Notation, 1d, part.First).Map(scale.AtShare)
            : Read(notation, whole.IfNone(part.Second), part.First)).As();
    }

    private (string Figure, Option<string> Unit) Labeled(Notation notation, double value, Option<int> places)
        => notation.UnitInfo
            .Map(unit => (
                Figure(UnitConverter.Default.ConvertValue(value, unit.QuantityInfo.BaseUnitInfo.UnitKey, unit.UnitKey).ToDouble(), places),
                Some(UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, Culture)).Filter(static abbreviation => abbreviation.Length > 0)))
            .IfNone(() => (Figure(value, places), None));

    private string Figure(double value, Option<int> places)
        => places.Map(held => value.ToString(string.Create(CultureInfo.InvariantCulture, $"F{held}"), Culture)).IfNone(() => value.ToString(Culture));

    private Option<double> Evaluated(string text)
        => double.TryParse(text, NumberStyles.Float, Culture, out double number)
            ? Some(number)
            : Try.lift(() => new NCalc.Expression(text, Culture).Evaluate<double>(CancellationToken.None)).Run().ToOption();

    private static NodaTime.Duration Rounded(NodaTime.Duration span, NodaTime.Duration smallest)
        => smallest.TotalTicks switch {
            > 0d => smallest * double.Round(span / smallest, MidpointRounding.ToEven),
            _ => span,
        };
}
