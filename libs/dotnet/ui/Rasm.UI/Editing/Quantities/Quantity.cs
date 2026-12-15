using System.Globalization;
using NodaTime.Text;
using UnitsNet.Units;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Quantity {
    internal Option<Enum> Shown
        => this switch {
            Angle { Unit: var unit } => unit,
            Unit { Of: var unit } => unit,
            Length { Dimension: 1 } => UnitsNet.Length.BaseUnit,
            Length { Dimension: 2 } => UnitsNet.Area.BaseUnit,
            Length { Dimension: 3 } => UnitsNet.Volume.BaseUnit,
            Length or Number or Time => None,
        };

    public sealed record Number(int Places = 2) : Quantity {
        public string Suffix { get; init; } = "";
    }

    public sealed record Length(int Dimension = 1) : Quantity;

    public sealed record Angle(AngleUnit Unit = AngleUnit.Degree) : Quantity;

    public sealed record Time(NodaTime.Duration Smallest) : Quantity;

    public sealed record Unit(Enum Of) : Quantity;
}

public sealed record QuantityFormat(CultureInfo Culture) {
    private const string Clock = "-H:mm:ss.FFFFFFFFF";

    public Func<Quantity, double, Option<(string Figure, Option<string> Unit)>> Written { get; init; } = static (_, _) => None;
    public Func<Quantity, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    private DurationPattern Timed => DurationPattern.CreateWithCulture(Clock, Culture);

    public string Write(Quantity quantity, double value) {
        (string figure, Option<string> unit) = Parts(quantity, value);
        return unit.Fold(figure, static (text, held) => string.Join(' ', text, held));
    }

    public (string Figure, Option<string> Unit) Parts(Quantity quantity, double value)
        => Written(quantity, value).IfNone(() => quantity.Shown
            .Map(unit => UnitsNet.Quantity.From(UnitsNet.UnitConverter.Default.ConvertValue(value, Based(unit), unit), unit))
            .Map(shown => (shown.Value.ToString(Culture), Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(shown.UnitKey, Culture)).Filter(static unit => unit.Length > 0)))
            .IfNone(() => (quantity switch {
                Quantity.Number { Places: var places, Suffix: var suffix } => string.Concat(value.ToString(string.Create(CultureInfo.InvariantCulture, $"F{places}"), Culture), suffix),
                Quantity.Time { Smallest: var smallest } => Timed.Format(Rounded(NodaTime.Duration.FromSeconds(value), smallest)),
                Quantity.Length or Quantity.Angle or Quantity.Unit => value.ToString(Culture),
            }, None)));

    public Fin<double> Read(Quantity quantity, double current, string text) {
        string held = text.Trim();
        return Parsed(quantity, text).IfNone(() => (United(quantity, held) || Portion(current, held) || Computed(quantity, held)).ToFin(Fault.Of(UIReason.Unreadable, text)));
    }

    private Option<double> United(Quantity quantity, string text)
        => quantity.Shown.Bind(unit => UnitsNet.Quantity.TryParse(Culture, UnitsNet.Quantity.GetUnitInfo(unit).QuantityInfo.QuantityType, text, out UnitsNet.IQuantity? parsed)
                ? Some(UnitsNet.UnitConverter.Default.ConvertValue(parsed.Value, parsed.UnitKey, Based(unit)).ToDouble())
                : None)
            || quantity switch {
                Quantity.Time => Timed.Parse(text).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span) ? Some(span.TotalSeconds) : None,
                Quantity.Number or Quantity.Length or Quantity.Angle or Quantity.Unit => None,
            };

    private Option<double> Portion(double current, string text)
        => text.EndsWith(Culture.NumberFormat.PercentSymbol, StringComparison.Ordinal)
            ? Evaluated(text[..^Culture.NumberFormat.PercentSymbol.Length]).Map(percent => current * percent / 100d)
            : None;

    private Option<double> Computed(Quantity quantity, string text)
        => Evaluated(quantity switch {
            Quantity.Number { Suffix: { Length: > 0 } suffix } when text.EndsWith(suffix, StringComparison.Ordinal) => text[..^suffix.Length],
            Quantity.Number or Quantity.Length or Quantity.Angle or Quantity.Time or Quantity.Unit => text,
        })
            .Map(number => quantity.Shown.Map(unit => UnitsNet.UnitConverter.Default.ConvertValue(number, unit, Based(unit)).ToDouble()).IfNone(number));

    private Option<double> Evaluated(string text) => Try.lift(() => new NCalc.Expression(text, Culture).Evaluate<double>()).Run().ToOption();

    private static UnitsNet.UnitKey Based(Enum unit) => UnitsNet.Quantity.GetUnitInfo(unit).QuantityInfo.BaseUnitInfo.UnitKey;

    private static NodaTime.Duration Rounded(NodaTime.Duration span, NodaTime.Duration smallest)
        => smallest.TotalTicks switch {
            > 0d => smallest * double.Round(span / smallest, MidpointRounding.ToEven),
            _ => span,
        };
}
