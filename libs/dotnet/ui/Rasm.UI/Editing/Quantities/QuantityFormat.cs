using System.Globalization;
using NodaTime.Text;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record QuantityFormat(CultureInfo Culture) {
    private const string Clock = "-H:mm:ss.FFFFFFFFF";

    public Func<Quantity, double, Option<string>> Written { get; init; } = static (_, _) => None;
    public Func<Quantity, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    public string Write(Quantity quantity, double value)
        => Written(quantity, value).IfNone(() => quantity switch {
            Quantity.Number { Places: var places, Suffix: var suffix } => value.ToString(string.Create(CultureInfo.InvariantCulture, $"F{places}"), Culture) + suffix,
            Quantity.Length => Write(new Quantity.Number(), value),
            Quantity.Angle { Unit: var unit } => Shown(unit, value),
            Quantity.Time { Smallest: var smallest } => DurationPattern.CreateWithCulture(Clock, Culture).Format(Rounded(NodaTime.Duration.FromSeconds(value), smallest)),
            Quantity.Unit { Of: var unit } => Shown(unit, value),
        });

    public Fin<double> Read(Quantity quantity, double current, string text)
        => Parsed(quantity, text).IfNone(() =>
            (United(quantity, text) || Portion(current, text) || Computed(text).Map(number => Held(quantity, number))).ToFin(Fault.Of(UIReason.Unreadable, text)));

    private string Shown(Enum unit, double value)
        => UnitsNet.Quantity.From(UnitsNet.UnitConverter.Default.ConvertValue(value, Base(unit), unit), unit).ToString(format: null, Culture);

    private Option<double> United(Quantity quantity, string text)
        => quantity switch {
            Quantity.Angle { Unit: var unit } => Converted(unit, text),
            Quantity.Unit { Of: var unit } => Converted(unit, text),
            Quantity.Time => DurationPattern.CreateWithCulture(Clock, Culture).Parse(text).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span)
                ? Some(span.TotalSeconds)
                : None,
            Quantity.Number or Quantity.Length => None,
        };

    private Option<double> Converted(Enum unit, string text)
        => UnitsNet.Quantity.TryParse(Culture, UnitsNet.Quantity.GetUnitInfo(unit).QuantityInfo.QuantityType, text, out UnitsNet.IQuantity? parsed)
            ? Some(UnitsNet.UnitConverter.Default.ConvertValue(parsed.Value, parsed.UnitKey, Base(unit)).ToDouble())
            : None;

    private Option<double> Portion(double current, string text)
        => text.Trim() switch {
            var held when held.EndsWith(Culture.NumberFormat.PercentSymbol, StringComparison.Ordinal)
                => Computed(held[..^Culture.NumberFormat.PercentSymbol.Length]).Map(percent => current * percent / 100d),
            _ => None,
        };

    private Option<double> Computed(string text) => Try.lift(() => new NCalc.Expression(text, Culture).Evaluate<double>()).Run().ToOption();

    private static double Held(Quantity quantity, double number)
        => quantity switch {
            Quantity.Angle { Unit: var unit } => UnitsNet.UnitConverter.Default.ConvertValue(number, unit, Base(unit)).ToDouble(),
            Quantity.Unit { Of: var unit } => UnitsNet.UnitConverter.Default.ConvertValue(number, unit, Base(unit)).ToDouble(),
            Quantity.Number or Quantity.Length or Quantity.Time => number,
        };

    private static UnitsNet.UnitKey Base(Enum unit) => UnitsNet.Quantity.GetUnitInfo(unit).QuantityInfo.BaseUnitInfo.UnitKey;

    private static NodaTime.Duration Rounded(NodaTime.Duration span, NodaTime.Duration smallest)
        => smallest.TotalTicks switch {
            > 0d => smallest * double.Round(span / smallest, MidpointRounding.ToEven),
            _ => span,
        };
}
