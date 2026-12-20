using System.Collections.Generic;
using System.Globalization;
using System.Text.RegularExpressions;
using NCalc;
using NCalc.Exceptions;
using NodaTime.Text;
using Rasm.Presentation.Typography;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Presentation.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Notation {
    internal Option<UnitInfo> UnitInfo
        => this switch {
            Angle { Unit: var unit } => Registered(UnitKey.ForUnit(unit)),
            Physical { Unit: var unit } => Registered(unit),
            Spatial { Power: 1 } => UnitsNet.Length.Info.BaseUnitInfo,
            Spatial { Power: 2 } => UnitsNet.Area.Info.BaseUnitInfo,
            Spatial { Power: 3 } => Volume.Info.BaseUnitInfo,
            Time => UnitsNet.Duration.Info.BaseUnitInfo,
            Spatial or Number => None,
        };

    private static Option<UnitInfo> Registered(UnitKey unit) => UnitsNetSetup.Default.Quantities.TryGetUnitInfo(unit, out UnitInfo? info) ? Some(info) : None;

    internal double Raised(double factor)
        => this switch {
            Spatial { Power: var power } => double.Pow(factor, power),
            Number or Angle or Time or Physical => 1d,
        };

    internal Notation Stepped(double step)
        => this is Time or Spatial { Places.IsSome: true } or Angle { Places.IsSome: true } or Physical { Places.IsSome: true }
            || step is not (> 0d and < double.PositiveInfinity)
            ? this
            : UnitInfo.Map(info => info.ConversionFromBase switch {
                { Exponent: 1, NestedFunction: null, Coefficient: var slope } => (slope * step).ToDouble(),
                var conversion => (conversion.Evaluate(step) - conversion.Evaluate(0)).ToDouble(),
            }).IfNone(step) switch {
                > 0d and < double.PositiveInfinity and var shown =>
                    toSeq(Range(0, 16)).Find(places => double.Abs(double.Round(shown, places, MidpointRounding.ToEven) - shown)
                            <= 2d * (shown - double.BitDecrement(shown)))
                        .Map(places => this switch {
                            Number number => number with { Decimals = places },
                            Spatial spatial => spatial with { Places = places },
                            Angle angle => angle with { Places = places },
                            Physical unit => unit with { Places = places },
                            Time => this,
                        }).IfNone(this),
                _ => this,
            };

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

public sealed partial record QuantityFormat(CultureInfo Culture) {
    private static readonly ExpressionConfiguration s_expressionConfig = ExpressionConfiguration.FromOptions(
        ExpressionOptions.IgnoreCaseAtBuiltInFunctions
        | ExpressionOptions.OverflowProtection
        | ExpressionOptions.NoStringTypeCoercion
        | ExpressionOptions.DisallowSingleEquals);

    private static readonly FrozenDictionary<string, object?> s_constants = new Dictionary<string, object?>(StringComparer.OrdinalIgnoreCase) {
        ["pi"] = double.Pi,
        ["e"] = double.E,
        ["tau"] = double.Tau,
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    private static readonly Func<CultureInfo, DurationPattern> s_time = memo<CultureInfo, DurationPattern>(static culture => DurationPattern.Create("-H:mm:ss.FFFFFFFFF", culture));

    public Func<Notation, double, Option<(string Figure, Option<string> Unit)>> Written { get; init; } = static (_, _) => None;
    public Func<Notation, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    private double SpatialFactor { get; init; } = 1d;

    public QuantityFormat Rescaled(double factor) => factor is 1d ? this : this with { SpatialFactor = SpatialFactor * factor };

    public string Write(Notation notation, double value) {
        (string figure, Option<string> unit) = Parts(notation, value);
        return unit.Fold(figure, (text, label) => label switch {
            ['°' or '′' or '″' or '\'' or '"'] => string.Concat(text, label),
            "%" or "٪" => PercentText(text),
            "‰" => string.Concat(text, label),
            _ => string.Join(' ', text, label),
        });
    }

    private string PercentText(string number) {
        string sign = Culture.NumberFormat.NegativeSign;
        bool negative = sign.Length > 0 && number.StartsWith(sign, StringComparison.Ordinal);
        double example = negative ? -Scale.Percent.Step : Scale.Percent.Step;
        return example.ToString("P0", Culture).Replace(1.ToString(Culture), negative ? number[sign.Length..] : number, StringComparison.Ordinal);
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

    public Fin<double> Read(Notation notation, double whole, string text)
        => ReadAmount(notation, whole, text.Trim(), text);

    public Fin<double> Read(Scale scale, double current, string text)
        => (text.Trim() switch {
            ['+', '=', .. var amount] => Delta(scale.Notation, current, amount).Map(delta => current + delta),
            ['-', '=', .. var amount] => Delta(scale.Notation, current, amount).Map(delta => current - delta),
            ['*', '=', .. var amount] => Read(Scale.Free.Notation, 1d, amount).Map(factor => current * factor),
            ['/', '=', .. var amount] => Read(Scale.Free.Notation, 1d, amount).Map(factor => current / factor),
            var amount when scale.Whole.IsNone && !scale.Endless && Percent(amount).IsSome && !IsRatio(scale.Notation)
                => Read(Scale.Free.Notation, 1d, amount).Map(scale.AtShare),
            var amount => ReadAmount(scale.Notation, scale.Whole.IfNone(current), amount, text),
        }).Bind(value => Finite(value, text));

    internal Fin<Seq<double>> Read(Scale scale, Seq<double> current, string text) {
        Seq<string> parts = current.Count is 1 ? [text.Trim()] : toSeq(text.Split(Culture.TextInfo.ListSeparator, StringSplitOptions.TrimEntries));
        return Fault.Unless(parts.Count == current.Count, PresentationReason.Unreadable, text)
            .Bind(_ => parts.Zip(current).TraverseM(part => Read(scale, part.Second, part.First)).As());
    }

    private Fin<double> Delta(Notation notation, double current, string text)
        => Read(notation, current, text).Map(entered => Percent(text.Trim()).IsSome ? entered : entered
            - notation.UnitInfo.Map(unit => ConvertToBase(0d, unit) * notation.Raised(SpatialFactor)).IfNone(0d));

    private Fin<double> ReadAmount(Notation notation, double whole, string text, string original) {
        double factor = notation.Raised(SpatialFactor);
        Option<UnitInfo> unit = notation.UnitInfo;
        return text switch {
            [] => Fault.Of(PresentationReason.Unreadable, original),
            _ when notation is Notation.Time && s_time(Culture).Parse(text).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span)
                => Finite(span.TotalSeconds, original),
            _ => Percent(text).Match(
                Some: amount => EvaluateNumeric(amount, original).Bind(value => Finite(value * Scale.Percent.Step * (IsRatio(notation) ? 1d : whole), original)),
                None: () => ParsedOrEvaluated(notation, unit,
                    notation is Notation.Number { Suffix.Length: > 0, Suffix: var suffix } && text.EndsWith(suffix, StringComparison.Ordinal)
                        ? text[..^suffix.Length].TrimEnd()
                        : text, original).Bind(value => Finite(value * factor, original))),
        };
    }

    private static bool IsRatio(Notation notation) => notation.UnitInfo.Exists(static unit => unit.QuantityInfo.QuantityType == typeof(Ratio));

    private Option<string> Percent(string text) {
        string sign = Culture.NumberFormat.NegativeSign;
        return Seq(Culture.NumberFormat.PercentSymbol, "%", "٪").Choose(symbol =>
            symbol.Length is 0 ? None
                : text.EndsWith(symbol, StringComparison.Ordinal) ? Some(text[..^symbol.Length].TrimEnd())
                : text.StartsWith(symbol, StringComparison.Ordinal) ? Some(text[symbol.Length..].TrimStart())
                : sign.Length > 0 && text.StartsWith(sign + symbol, StringComparison.Ordinal)
                    ? Some(sign + text[(sign.Length + symbol.Length)..].TrimStart())
                    : None).Head.Map(number => sign.Length > 0 && number.EndsWith(sign, StringComparison.Ordinal)
                        ? sign + number[..^sign.Length].TrimEnd()
                        : number);
    }

    // --- [EVALUATION]

    private Fin<double> ParsedOrEvaluated(Notation notation, Option<UnitInfo> unit, string text, string original)
        => Parsed(notation, text).Match(
            Some: result => result.BindFail(_ => EvaluateSeparated(notation, unit, text, original, forwardScalarToHost: true)),
            None: () => EvaluateSeparated(notation, unit, text, original, forwardScalarToHost: false));

    private Fin<double> EvaluateSeparated(Notation notation, Option<UnitInfo> unit, string text, string original, bool forwardScalarToHost)
        => unit.Bind(info => ParsedQuantity(info, text)
            || SplitTrailingUnit(info, text).Bind(pair => EvaluateNumeric(pair.Expression, original).ToOption().Map(number => Fin.Succ(ConvertToBase(number, pair.Matched))))
            || EvaluatedUnits(info, text, original)).IfNone(() => EvaluateNumeric(text, original).Bind(number => {
                double converted = unit.Map(info => ConvertToBase(number, info)).IfNone(number);
                return forwardScalarToHost && notation is not Notation.Number
                    ? Parsed(notation, number.ToString("R", Culture)).IfNone(() => converted)
                    : converted;
            }));

    private Option<Fin<double>> ParsedQuantity(UnitInfo info, string text)
        => Quantity.TryParse(Culture, info.QuantityInfo.QuantityType, text, out IQuantity? parsed)
            ? Some(Finite(UnitConverter.Default.ConvertValue(parsed.Value, parsed.UnitKey, info.QuantityInfo.BaseUnitInfo.UnitKey).ToDouble(), text))
            : None;

    private Option<Fin<double>> EvaluatedUnits(UnitInfo info, string text, string original) {
        string plain = NormalizeExpression(text);
        string converted = Literals.Replace(plain, match =>
            MatchedUnit(info, match.Groups["unit"].Value).Map(unit =>
                UnitConverter.Default.ConvertValue(double.Parse(match.Groups["amount"].ValueSpan, CultureInfo.InvariantCulture), unit.UnitKey, info.UnitKey)
                    .ToDouble().ToString("R", CultureInfo.InvariantCulture)).IfNone(match.Value));
        return string.Equals(plain, converted, StringComparison.Ordinal)
            ? None
            : Some(EvaluateNCalc(converted, original).Map(value => ConvertToBase(value, info)));
    }

    private Option<(string Expression, UnitInfo Matched)> SplitTrailingUnit(UnitInfo info, string text)
        => TrailingUnit.Match(text) is { Success: true } match && match.Index > 0
            ? MatchedUnit(info, match.Value).Map(unit => (text[..match.Index].TrimEnd(), unit))
            : None;

    private Option<UnitInfo> MatchedUnit(UnitInfo info, string text)
        => UnitParser.Default.TryParse(text, info.QuantityInfo.UnitType, Culture, out Enum? parsed)
            ? Optional(info.QuantityInfo.UnitInfos.FirstOrDefault(candidate => candidate.Value.Equals(parsed)))
            : None;

    private static double ConvertToBase(double value, UnitInfo unit)
        => UnitConverter.Default.ConvertValue(value, unit.UnitKey, unit.QuantityInfo.BaseUnitInfo.UnitKey).ToDouble();

    private Fin<double> EvaluateNumeric(string text, string original)
        => text.Trim() switch {
            [] => Fault.Of(PresentationReason.Unreadable, original),
            var plain when double.TryParse(plain, NumberStyles.Float | NumberStyles.AllowThousands, Culture, out double direct)
                && ProperGrouping(plain) => Finite(direct, original),
            var plain => EvaluateNCalc(NormalizeExpression(plain), original),
        };

    private bool ProperGrouping(string number) {
        NumberFormatInfo format = Culture.NumberFormat;
        string separator = format.NumberGroupSeparator;
        string whole = number.Split([format.NumberDecimalSeparator, "e", "E"], 2, StringSplitOptions.None)[0];
        string[] groups = whole.Replace(format.NegativeSign, "", StringComparison.Ordinal)
            .Replace(format.PositiveSign, "", StringComparison.Ordinal).Split(separator);
        int[] sizes = format.NumberGroupSizes;
        return separator.Length is 0 || groups.Length is 1
            || (sizes.Length > 0 && groups.Reverse().Select((value, index) => (value.Length, index))
                .All(row => sizes[int.Min(row.index, sizes.Length - 1)] is var size
                    && (row.index == groups.Length - 1 ? row.Length > 0 && (size is 0 || row.Length <= size) : row.Length == size)));
    }

    private static Fin<double> EvaluateNCalc(string expression, string original)
        => Try.lift(() => new Expression(expression, s_expressionConfig, new ExpressionContext(s_constants), CultureInfo.InvariantCulture).Evaluate(CancellationToken.None))
            .Run()
            .MapFail(error => error.ToException() switch {
                OverflowException or DivideByZeroException or NCalcEvaluationException { InnerException: OverflowException or DivideByZeroException }
                    => Fault.Of(PresentationReason.Range, original, inner: error),
                _ => Fault.Of(PresentationReason.Unreadable, original, inner: error),
            })
            .Bind(evaluated => evaluated switch {
                double number => Finite(number, original),
                float number => Finite(number, original),
                decimal number => Finite((double)number, original),
                sbyte number => number,
                byte number => number,
                short number => number,
                ushort number => number,
                int number => number,
                uint number => number,
                long number => number,
                ulong number => number,
                _ => Fault.Of(PresentationReason.Unreadable, original),
            });

    // --- [NORMALIZATION]

    [GeneratedRegex("""(?:(?<![\p{L}0-9_.])(?<amount>(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)\s*(?<unit>[\p{L}°′″'"²³]+(?:[/·][\p{L}°′″'"²³]+)*))""", RegexOptions.CultureInvariant)]
    private static partial Regex Literals { get; }

    [GeneratedRegex("""[\p{L}°′″'"²³]+(?:[/·][\p{L}°′″'"²³]+)*$""", RegexOptions.CultureInvariant)]
    private static partial Regex TrailingUnit { get; }

    [GeneratedRegex(@"[^\u0000-\u007F]", RegexOptions.CultureInvariant)]
    private static partial Regex NonAscii { get; }

    private string NormalizeExpression(string text) {
        NumberFormatInfo format = Culture.NumberFormat;
        string signs = text.Replace(format.NegativeSign, "-", StringComparison.Ordinal).Replace(format.PositiveSign, "+", StringComparison.Ordinal);
        return NonAscii.Replace(signs, static match => match.ValueSpan[0] switch {
            '−' or '–' => "-",
            '×' or '⋅' => "*",
            '÷' => "/",
            char digit when CharUnicodeInfo.GetDecimalDigitValue(digit) is >= 0 and var value => ((char)('0' + value)).ToString(),
            _ => match.Value,
        })
            .Replace(format.NumberDecimalSeparator, ".", StringComparison.Ordinal)
            .Replace(Culture.TextInfo.ListSeparator, ",", StringComparison.Ordinal);
    }

    private static Fin<double> Finite(double value, string original)
        => double.IsFinite(value) ? value : Fault.Of(PresentationReason.Range, original);

    private (string Figure, Option<string> Unit) Labeled(Notation notation, double value, Option<int> places)
        => notation.UnitInfo
            .Map(unit => (
                Figure(UnitConverter.Default.ConvertValue(value, unit.QuantityInfo.BaseUnitInfo.UnitKey, unit.UnitKey).ToDouble(), places),
                Some(UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, Culture)).Filter(static abbreviation => abbreviation.Length > 0)))
            .IfNone(() => (Figure(value, places), None));

    private string Figure(double value, Option<int> places)
        => places.Map(held => value.ToString(string.Create(CultureInfo.InvariantCulture, $"F{held}"), Culture)).IfNone(() => value.ToString(Culture));

    private static NodaTime.Duration Rounded(NodaTime.Duration span, NodaTime.Duration smallest)
        => smallest.TotalTicks switch {
            > 0d => smallest * double.Round(span / smallest, MidpointRounding.ToEven),
            _ => span,
        };
}
