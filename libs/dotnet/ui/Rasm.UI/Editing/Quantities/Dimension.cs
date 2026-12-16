using System.Globalization;
using NodaTime.Text;
using UnitsNet.Units;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Dimension {
    internal Option<UnitsNet.UnitInfo> UnitInfo
        => this switch {
            Angle { Unit: var unit } => Registered(unit),
            Physical { Of: var unit } => Registered(unit),
            Spatial { Power: 1 } => UnitsNet.Length.Info.BaseUnitInfo,
            Spatial { Power: 2 } => UnitsNet.Area.Info.BaseUnitInfo,
            Spatial { Power: 3 } => UnitsNet.Volume.Info.BaseUnitInfo,
            Spatial or Number or Time => None,
        };

    private static Option<UnitsNet.UnitInfo> Registered(Enum unit)
        => UnitsNet.UnitsNetSetup.Default.Quantities.TryGetUnitInfo(unit, out UnitsNet.UnitInfo? info) ? Some(info) : None;

    internal double Raised(double factor)
        => this switch {
            Spatial { Power: var power } => double.Pow(factor, power),
            Number or Angle or Time or Physical => 1d,
        };

    internal Dimension Stepped(double step)
        => Some(step).Filter(static held => held is > 0d and < double.PositiveInfinity)
            .Map(held => UnitInfo.Map(unit => unit.ConversionFromBase switch {
                { Exponent: 1, NestedFunction: null } linear => (linear.Coefficient * held).ToDouble(),
                var conversion => conversion.Evaluate(held).ToDouble(),
            }).IfNone(held))
            .Bind(static shown => toSeq(Range(0, 16)).Find(places => (float)double.Round(shown, places, MidpointRounding.ToEven) == (float)shown))
            .Map(places => this switch {
                Number number => number with { Decimals = places },
                Spatial spatial => spatial with { Places = places },
                Angle angle => angle with { Places = places },
                Physical unit => unit with { Places = places },
                Time => this,
            })
            .IfNone(this);

    public sealed record Number(int Decimals = 2) : Dimension {
        public bool Signed { get; init; }
        public string Suffix { get; init; } = "";
    }

    public sealed record Spatial(int Power = 1) : Dimension {
        public Option<int> Places { get; init; }
    }

    public sealed record Angle(AngleUnit Unit = AngleUnit.Degree) : Dimension {
        public Option<int> Places { get; init; }
    }

    public sealed record Time(NodaTime.Duration Smallest) : Dimension;

    public sealed record Physical(Enum Of) : Dimension {
        public Option<int> Places { get; init; }
    }
}

public sealed record QuantityFormat(CultureInfo Culture) {
    public Func<Dimension, double, Option<(string Figure, Option<string> Unit)>> Written { get; init; } = static (_, _) => None;
    public Func<Dimension, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    public QuantityFormat Rescaled(double factor)
        => this with {
            Written = (dimension, value) => Written(dimension, value / dimension.Raised(factor)),
            Parsed = (dimension, text) => Parsed(dimension, text).Map(read => read.Map(value => value * dimension.Raised(factor))),
        };

    private static readonly Func<CultureInfo, DurationPattern> s_time = memo<CultureInfo, DurationPattern>(static culture => DurationPattern.Create("-H:mm:ss.FFFFFFFFF", culture));

    public string Write(Dimension quantity, double value) {
        (string figure, Option<string> unit) = Parts(quantity, value);
        return unit.Fold(figure, static (text, held) => string.Join(' ', text, held));
    }

    public (string Figure, Option<string> Unit) Parts(Dimension quantity, double value)
        => Written(quantity, value).IfNone(() => quantity switch {
            Dimension.Number number => (string.Concat(number.Signed && value > 0d ? Culture.NumberFormat.PositiveSign : "", Figure(value, number.Decimals), number.Suffix), None),
            Dimension.Time { Smallest: var smallest } => (s_time(Culture).Format(Rounded(NodaTime.Duration.FromSeconds(value), smallest)), None),
            Dimension.Spatial { Places: var places } => Labeled(quantity, value, places),
            Dimension.Angle { Places: var places } => Labeled(quantity, value, places),
            Dimension.Physical { Places: var places } => Labeled(quantity, value, places),
        });

    public Fin<double> Read(Dimension quantity, double whole, string text) {
        string held = text.Trim();
        Option<Fin<double>> hosted = Parsed(quantity, text);
        Option<UnitsNet.UnitInfo> unit = quantity.UnitInfo;
        Option<double> decoded = hosted.Bind(static parsed => parsed.ToOption())
                || unit.Bind(info => UnitsNet.Quantity.TryParse(Culture, info.QuantityInfo.QuantityType, held, out UnitsNet.IQuantity? parsed) ? Some(parsed.Based) : None)
                || quantity switch {
                    Dimension.Time => s_time(Culture).Parse(held).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span) ? Some(span.TotalSeconds) : None,
                    Dimension.Number or Dimension.Spatial or Dimension.Angle or Dimension.Physical => None,
                }
                || Portion(whole, held);
        return decoded.Match(Some: static value => value, None: () => hosted.IfNone(() => Evaluated(quantity switch {
            Dimension.Number { Suffix: { Length: > 0 } suffix } when held.EndsWith(suffix, StringComparison.Ordinal) => held[..^suffix.Length],
            Dimension.Number or Dimension.Spatial or Dimension.Angle or Dimension.Time or Dimension.Physical => held,
        }).Map(number => unit.Map(info => info.ConversionToBase.Evaluate(number).ToDouble()).IfNone(number)).ToFin(Fault.Of(UIReason.Unreadable, text))));
    }

    private (string Figure, Option<string> Unit) Labeled(Dimension quantity, double value, Option<int> places)
        => quantity.UnitInfo
            .Map(unit => (
                Figure(unit.ConversionFromBase.Evaluate(value).ToDouble(), places),
                Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, Culture)).Filter(static abbreviation => abbreviation.Length > 0)))
            .IfNone(() => (Figure(value, places), None));

    private string Figure(double value, Option<int> places)
        => places.Map(held => value.ToString(string.Create(CultureInfo.InvariantCulture, $"F{held}"), Culture)).IfNone(() => value.ToString(Culture));

    private Option<double> Portion(double whole, string text)
        => text.EndsWith(Culture.NumberFormat.PercentSymbol, StringComparison.Ordinal)
            ? Evaluated(text[..^Culture.NumberFormat.PercentSymbol.Length]).Map(percent => whole * percent / 100d)
            : None;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantityBases {
    extension(UnitsNet.IQuantity quantity) {
        internal double Based => UnitsNet.QuantityExtensions.GetUnitInfo(quantity).ConversionToBase.Evaluate(quantity.Value).ToDouble();
    }
}
