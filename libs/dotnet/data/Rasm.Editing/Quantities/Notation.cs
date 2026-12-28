using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;
using NCalc;
using NCalc.Exceptions;
using NodaTime.Text;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Editing.Quantities;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Notation {
    public sealed record Number(int Decimals = 2) : Notation {
        public bool Signed { get; init; }
        public string Suffix { get; init; } = "";

        internal string Bare(string text)
            => Suffix.Length > 0 && text.EndsWith(Suffix, StringComparison.Ordinal) ? text[..^Suffix.Length].TrimEnd() : text;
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
        internal int CoordinatePower { get; init; }
    }

    private static readonly FrozenDictionary<int, UnitInfo> s_spatial = ((QuantityInfo[])[
        UnitsNet.Length.Info, UnitsNet.Area.Info, Volume.Info, AreaMomentOfInertia.Info, WarpingMomentOfInertia.Info,
        ReciprocalLength.Info, ReciprocalArea.Info,
    ]).ToFrozenDictionary(static quantity => quantity.BaseDimensions.Length, static quantity => quantity.BaseUnitInfo);

    public Seq<UnitKey> Subunits { get; init; }
    public Option<UnitKey> Stored { get; init; }

    // --- [UNITS]

    public Option<UnitInfo> UnitInfo
        => this switch {
            Angle { Unit: var unit } => Registered(UnitKey.ForUnit(unit)),
            Physical { Unit: var unit } => Registered(unit),
            Spatial { Power: var power } when s_spatial.TryGetValue(power, out UnitInfo? unit) => Some(unit),
            Time => UnitsNet.Duration.Info.BaseUnitInfo,
            Spatial or Number => None,
        };

    public Seq<UnitInfo> CompatibleUnits => UnitInfo.Map(static info => toSeq(info.QuantityInfo.UnitInfos)).IfNone([]);

    internal Seq<UnitInfo> Components
        => UnitInfo.Map(main => Additive(main)
            ? main.Cons(Subunits.Choose(Registered).Filter(part => part.QuantityInfo.QuantityType == main.QuantityInfo.QuantityType && Additive(part)))
            : Seq(main)).IfNone([]);

    public static Notation Of<TUnit>(TUnit unit) where TUnit : struct, Enum
        => Of(UnitKey.ForUnit(unit));

    internal static Notation Of(UnitKey unit)
        => unit.UnitEnumType == typeof(AngleUnit) ? new Angle(unit.ToUnit<AngleUnit>()) : new Physical(unit);

    public Option<Notation> In(UnitKey unit)
        => from current in UnitInfo
           from target in Registered(unit)
           where target.QuantityInfo.QuantityType == current.QuantityInfo.QuantityType
           select (this switch {
               Angle angle => (Notation)(angle with { Unit = unit.ToUnit<AngleUnit>() }),
               Spatial spatial => new Physical(unit) { Places = spatial.Places, CoordinatePower = spatial.Power },
               Physical physical => physical with { Unit = unit },
               Number or Time => new Physical(unit),
           }) with { Subunits = [], Stored = Stored };

    public static Notation Storing(UnitKey unit)
        => Registered(unit).Map(static info => (Info: info, Based: info.UnitKey == info.QuantityInfo.BaseUnitInfo.UnitKey)).Map(held => ((unit.UnitEnumType, held.Based) switch {
            (var units, _) when units == typeof(RatioUnit) => Scale.Percent.Notation,
            (var units, true) when units == typeof(AngleUnit) => Scale.Angle.Notation,
            (_, true) when s_spatial.TryGetValue(held.Info.QuantityInfo.BaseDimensions.Length, out UnitInfo? spatial) && spatial == held.Info => new Spatial(held.Info.QuantityInfo.BaseDimensions.Length),
            _ => Of(unit),
        }) with { Stored = held.Based ? None : Some(unit) }).IfNone(static () => new Number());

    internal static bool Additive(UnitInfo unit) => QuantityValue.IsZero(unit.ConversionToBase.Evaluate(QuantityValue.Zero));

    private static Option<UnitInfo> Registered(UnitKey unit)
        => UnitsNetSetup.Default.Quantities.TryGetUnitInfo(unit, out UnitInfo? info) ? Some(info) : None;

    // --- [CONVERSION]

    public double FromBase(double value) => Converted(Grounded(value), UnitInfo, fromBase: true);

    public double ToBase(double value) => Converted(Converted(value, UnitInfo, fromBase: false), StoredUnit, fromBase: true);

    public double DeltaFromBase(double delta, double around = 0d)
        => Converted(Converted(delta, StoredUnit, fromBase: false, Grounded(around)), UnitInfo, fromBase: true, Grounded(around));

    public double DeltaToBase(double delta, double around = 0d)
        => Converted(Converted(delta, UnitInfo, fromBase: false, Grounded(around)), StoredUnit, fromBase: true, Grounded(around));

    private Option<UnitInfo> StoredUnit => Stored.Bind(Registered);

    internal double Grounded(double value) => Converted(value, StoredUnit, fromBase: false);

    internal double Kept(double value) => Converted(value, StoredUnit, fromBase: true);

    internal QuantityValue Returned(QuantityValue value, Option<QuantityValue> around = default)
        => StoredUnit.Map(unit => Converted(value, unit, fromBase: true, around)).IfNone(value);

    internal double ZeroBase => ToBase(0d) is var zero && double.IsFinite(zero) ? zero : 0d;

    internal bool Uniform => UnitInfo.ForAll(static unit => unit.ConversionToBase is { Exponent: 1, NestedFunction: null });

    internal double Raised(double factor)
        => this switch {
            Spatial { Power: var power } => double.Pow(factor, power),
            Physical { CoordinatePower: var power } => double.Pow(factor, power),
            Number or Angle or Time => 1d,
        };

    internal static QuantityValue Converted(QuantityValue value, UnitInfo unit, bool fromBase = false, Option<QuantityValue> around = default)
        => (fromBase ? unit.ConversionFromBase : unit.ConversionToBase) switch {
            var conversion when around.IsNone => conversion.Evaluate(value),
            { Exponent: 1, NestedFunction: null, Coefficient: var slope } => slope * value,
            _ => around.Map(at => fromBase
                ? Converted(at + value, unit, fromBase: true) - Converted(at, unit, fromBase: true)
                : Converted(Converted(at, unit, fromBase: true) + value, unit) - at).IfNone(QuantityValue.NaN),
        };

    private static double Converted(double value, Option<UnitInfo> unit, bool fromBase, Option<double> around = default)
        => double.IsFinite(value)
            ? unit.Filter(static held => held.UnitKey != held.QuantityInfo.BaseUnitInfo.UnitKey)
                .Map(held => BinaryValue(Converted(DecimalValue(value), held, fromBase, around.Map(DecimalValue)))).IfNone(value)
            : value;

    internal static QuantityValue DecimalValue(double value)
        => double.IsFinite(value) ? QuantityValue.Parse(value.ToString("R", CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture) : value;

    internal static double BinaryValue(QuantityValue value)
        => value.ToDouble() is var number && (double.IsNormal(number) || QuantityValue.IsZero(value) || !QuantityValue.IsFinite(value))
            ? number : double.Parse(value.ToString("G17", CultureInfo.InvariantCulture), CultureInfo.InvariantCulture);

    // --- [PRECISION]

    internal static double Shortest(double value)
        => double.Parse(value.ToString("G15", CultureInfo.InvariantCulture), CultureInfo.InvariantCulture) is var nearby
            && double.Abs(value - nearby) <= 2d * double.Abs(value - double.BitDecrement(value)) ? nearby : value;

    internal Notation Stepped(double step) => step > 0d ? Precise(Converted(Converted(step, StoredUnit, fromBase: false, 0d), Components.Last, fromBase: true, around: 0d)) : this;

    internal Notation Precise(double shown) {
        return double.Abs(shown) is > 0d and < double.PositiveInfinity and var step && DecimalPlaces(step) is var places
            ? this switch {
                Number number => number with { Decimals = places },
                Spatial { Places.IsNone: true } spatial => spatial with { Places = places },
                Angle { Places.IsNone: true } angle => angle with { Places = places },
                Physical { Places.IsNone: true } physical => physical with { Places = places },
                Spatial or Angle or Physical or Time => this,
            } : this;

        static int DecimalPlaces(double step) {
            string[] parts = Shortest(step).ToString("R", CultureInfo.InvariantCulture).Split('E');
            return int.Max(0, parts[0].Length - 1 - (parts[0].IndexOf('.', StringComparison.Ordinal) is >= 0 and var point ? point : parts[0].Length - 1)
                - (parts is [_, var exponent] ? int.Parse(exponent, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture) : 0));
        }
    }
}

public sealed partial record QuantityFormat(CultureInfo Culture) {
    private static readonly ExpressionConfiguration s_expressionConfig = ExpressionConfiguration.FromOptions(
        ExpressionOptions.IgnoreCaseAtBuiltInFunctions | ExpressionOptions.OverflowProtection
        | ExpressionOptions.NoStringTypeCoercion | ExpressionOptions.DisallowSingleEquals);

    private static readonly FrozenDictionary<string, object?> s_constants = new Dictionary<string, object?>(StringComparer.OrdinalIgnoreCase) {
        ["pi"] = double.Pi,
        ["e"] = double.E,
        ["tau"] = double.Tau,
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    [Description("How a host writes a number, in plain digits with a point. The digits and the decimal mark of the language are put in afterwards")]
    public Func<Notation, double, Option<(string Figure, Option<string> Unit)>> Written { get; init; } = static (_, _) => None;
    public Func<Notation, string, Option<Fin<double>>> Parsed { get; init; } = static (_, _) => None;

    public bool Grouped { get; init; }

    private double SpatialFactor { get; init; } = 1d;

    private DurationPattern TimePattern => DurationPattern.Create("-H:mm:ss.FFFFFFFFF", Culture);

    public QuantityFormat Rescaled(double factor)
        => SpatialFactor * factor is > 0d and < double.PositiveInfinity and var combined && combined != SpatialFactor
            ? this with { SpatialFactor = combined } : this;

    // --- [WRITING]

    public string Write(Notation notation, double value) {
        (string figure, Option<string> unit) = Parts(notation, value);
        return unit.Fold(figure, Joined);
    }

    public string Write(Notation notation, Seq<double> values) => Listed(values.Map(value => Write(notation, value)));

    public string Listed(Seq<string> items) => string.Join($"{Culture.TextInfo.ListSeparator} ", items);

    public (string Figure, Option<string> Unit) Parts(Notation notation, double value) {
        Notation shown = notation with { Stored = None };
        double amount = notation.Grounded(value / notation.Raised(SpatialFactor));
        return Written(shown, amount).Map(held => held with { Figure = Culture.WithDigits(Marked(held.Figure)) }).IfNone(() => shown switch {
            Notation.Number number => (string.Concat(Figure(amount, number.Decimals, number.Signed), number.Suffix), None),
            Notation.Time { Smallest: var smallest } => (TimeText(smallest), None),
            Notation.Spatial spatial => Labeled(spatial, amount, spatial.Places),
            Notation.Angle angle => Labeled(angle, amount, angle.Places),
            Notation.Physical physical => Labeled(physical, amount, physical.Places),
        });

        string TimeText(NodaTime.Duration smallest)
            => amount > NodaTime.Duration.MinValue.TotalSeconds && amount < NodaTime.Duration.MaxValue.TotalSeconds
                ? Culture.WithDigits(TimePattern.Format(NodaTime.Duration.FromSeconds(amount) is var span && smallest > NodaTime.Duration.Zero
                    ? NodaTime.Duration.FromNanoseconds(BigInteger.Clamp(
                        QuantityValue.Round((QuantityValue)span.ToBigIntegerNanoseconds() / (QuantityValue)smallest.ToBigIntegerNanoseconds(), MidpointRounding.ToEven)
                            * smallest.ToBigIntegerNanoseconds(),
                        NodaTime.Duration.MinValue.ToBigIntegerNanoseconds(), NodaTime.Duration.MaxValue.ToBigIntegerNanoseconds()))
                    : span))
                : Figure(amount, None);
    }

    private string Marked(string figure) => Culture.NumberFormat.NativeDigits[0] is "٠" or "۰" ? DecimalPoint.Replace(figure, "٫") : figure;

    private (string Figure, Option<string> Unit) Labeled(Notation notation, double value, Option<int> places) {
        Seq<UnitInfo> components = notation.Components;
        return components.Last.Filter(_ => components.Count > 1 && double.IsFinite(value)).Match(
            Some: finest => (Mixed(finest), Option<string>.None),
            None: () => (Figure(notation.FromBase(value), places), components.Head.Bind(Label)));

        string Mixed(UnitInfo finest) {
            QuantityValue exact = Notation.Converted(Notation.DecimalValue(value), finest, fromBase: true);
            QuantityValue total = places.Map(count => QuantityValue.Round(exact, int.Max(0, count), MidpointRounding.AwayFromZero))
                .IfNone(() => Notation.DecimalValue(Notation.Shortest(Notation.BinaryValue(exact))));
            string text = string.Join(' ', components.Fold((Remaining: Notation.Converted(QuantityValue.Abs(total), finest), Written: Seq<string>()), (held, unit) => {
                bool last = unit.UnitKey == finest.UnitKey;
                QuantityValue amount = Notation.Converted(held.Remaining, unit, fromBase: true);
                QuantityValue shown = last ? amount : QuantityValue.Round(amount, MidpointRounding.ToZero);
                return (held.Remaining - Notation.Converted(shown, unit),
                    held.Written.Add(Label(unit).Fold(Figure(Notation.BinaryValue(shown), last ? places : Some(0)), Joined)));
            }).Written);
            return QuantityValue.IsNegative(total) ? string.Concat(Culture.NumberFormat.NegativeSign, text) : text;
        }
    }

    private Option<string> Label(UnitInfo unit)
        => UnitAbbreviationsCache.Default.GetUnitAbbreviations(unit, Culture) is [{ Length: > 0 } label, ..]
            ? Some(label switch {
                "%" when Culture.NumberFormat.PercentSymbol is { Length: > 0 } percent => percent,
                "‰" when Culture.NumberFormat.PerMilleSymbol is { Length: > 0 } perMille => perMille,
                _ => label,
            }) : None;

    private string Joined(string figure, string label) {
        return Plain(label) switch {
            "%" => PercentText(),
            "°" or "'" or "″" or "‰" => string.Concat(figure, label),
            _ => string.Join(' ', figure, label),
        };

        string PercentText() {
            NumberFormatInfo format = Culture.NumberFormat;
            bool negative = format.NegativeSign.Length > 0 && figure.StartsWith(format.NegativeSign, StringComparison.Ordinal);
            NumberFormatInfo layout = new() {
                NegativeSign = "\u001e", PercentSymbol = "\u001f",
                PercentPositivePattern = format.PercentPositivePattern, PercentNegativePattern = format.PercentNegativePattern,
            };
            double sample = negative ? -Scale.Percent.Step : Scale.Percent.Step;
            string template = sample.ToString("P0", layout).Replace("1", "{0}", StringComparison.Ordinal)
                .Replace(layout.PercentSymbol, "{1}", StringComparison.Ordinal).Replace(layout.NegativeSign, "{2}", StringComparison.Ordinal);
            return string.Format(CultureInfo.InvariantCulture, template, negative ? figure[format.NegativeSign.Length..] : figure, label, format.NegativeSign);
        }
    }

    private string Figure(double value, Option<int> places, bool signed = false) {
        string format = places.Map(count => string.Create(CultureInfo.InvariantCulture, $"{(Grouped ? 'N' : 'F')}{int.Clamp(count, 0, -double.ILogB(double.Epsilon))}")).IfNone("G");
        string text = (value is 0d ? 0d : value).ToString(format, Culture);
        return Culture.WithDigits((signed || double.IsNegative(value)) && double.TryParse(text, NumberStyles.Float | NumberStyles.AllowThousands, Culture, out double shown) && double.IsFinite(shown)
            ? shown switch {
                0d when text.StartsWith(Culture.NumberFormat.NegativeSign, StringComparison.Ordinal) => text[Culture.NumberFormat.NegativeSign.Length..],
                > 0d when signed => string.Concat(Culture.NumberFormat.PositiveSign, text),
                _ => text,
            } : text);
    }

    // --- [READING]

    public Fin<double> Read(Notation notation, double whole, string text) => ReadAmount(notation, whole, text);

    public Fin<double> ReadDelta(Notation notation, double current, string text) => ReadAmount(notation, current, text, Some(1));

    public Fin<double> Read(Scale scale, double current, string text)
        => (Plain(text.Trim()) switch {
            [('+' or '-') and var sign, '=', .. var amount]
                => ReadAmount(scale.Notation, current, amount, Some(sign is '-' ? -1 : 1)).Map(delta => current + delta),
            [('*' or '/') and var sign, '=', .. var amount]
                => Read(Scale.Free.Notation, 1d, amount).Map(factor => sign is '*' ? current * factor : current / factor),
            var amount when scale.Whole.IsNone && !scale.Endless && Percent(amount).IsSome && PercentUnit(scale.Notation).IsNone
                => Read(Scale.Free.Notation, 1d, text).Map(scale.AtShare),
            _ => Read(scale.Notation, scale.Whole.IfNone(current), text),
        }).Bind(value => Finite(value, text));

    public Fin<Seq<double>> Read(Scale scale, Seq<double> current, string text, bool expand = false) {
        Seq<string> parts = current.Count is 1 ? [text] : Components(Plain(text));
        Seq<double> basis = expand && current.IsEmpty ? parts.Map(_ => scale.Origin) : current;
        return Fault.Unless(parts.Count == basis.Count, EditingReason.Unreadable, text)
            .Bind(_ => parts.Zip(basis).TraverseM(part => Read(scale, part.Second, part.First)).As());

        Seq<string> Components(string plain) {
            (int cursor, Seq<string> entries) = Lexemes(plain)
                .Filter(static token => token.TopLevel && token.Match.Groups["separator"].Success)
                .Fold((Cursor: 0, Parts: Seq<string>()), (held, token) => (
                    token.Match.Index + token.Match.Length, held.Parts.Add(plain[held.Cursor..token.Match.Index])));
            return entries.Add(plain[cursor..]);
        }
    }

    private Fin<double> ReadAmount(Notation notation, double whole, string original, Option<int> direction = default) {
        string trimmed = original.Trim();
        string held = notation is Notation.Number number ? number.Bare(trimmed) : trimmed;
        string text = Plain(held);
        int sign = direction.IfNone(1);
        QuantityValue factor = Notation.DecimalValue(notation.Raised(SpatialFactor));
        QuantityValue grounded = Notation.DecimalValue(notation.Grounded(whole));
        Option<QuantityValue> around = direction.Map(_ => grounded / factor);
        Fin<QuantityValue> amount = text switch {
            [] => Fault.Of(EditingReason.Unreadable, original),
            _ when notation is Notation.Time && TimePattern.Parse(text).TryGetValue(NodaTime.Duration.Zero, out NodaTime.Duration span)
                => Notation.DecimalValue(span.TotalSeconds) * sign,
            _ => Percent(text).Match(
                Some: share => Evaluated(share, original).Map(value => PercentUnit(notation)
                    .Map(unit => Notation.Converted(value * sign, unit, around: around) * factor)
                    .IfNone(() => Ratio.FromPercent(value * sign).DecimalFractions * grounded)),
                None: () => Based(notation with { Stored = None }, held, text, original, around, sign).Map(value => value * factor)),
        };
        return amount.Bind(value => Finite(Notation.BinaryValue(notation.Returned(value, around)), original));
    }

    private Option<UnitInfo> PercentUnit(Notation notation) => notation.UnitInfo.Bind(unit => MatchedUnit(unit, "%"));

    private static Option<string> Percent(string text)
        => (text switch {
            [('+' or '-') and var sign, '%', .. var number] => Some($"{sign}{number.Trim()}"),
            ['%', .. var number] => Some(number.Trim()),
            [.. var number, '%'] => Some(number.Trim()),
            _ => None,
        }).Map(static number => number is [.. var magnitude, '-'] ? $"-{magnitude.TrimEnd()}" : number)
            .Filter(static number => !number.Contains('%', StringComparison.Ordinal));

    private static Fin<double> Finite(double value, string original)
        => double.IsFinite(value) ? value : Fault.Of(EditingReason.Range, original);

    // --- [MEASUREMENTS]

    private Fin<QuantityValue> Based(Notation notation, string input, string text, string original, Option<QuantityValue> around, int sign) {
        Option<UnitInfo> info = notation.UnitInfo;
        Option<Fin<double>> offered = around.IsNone || info.ForAll(Notation.Additive) ? Parsed(notation, DecimalDigits(input)) : None;
        return offered.Filter(static result => result.IsSucc).Map(Signed)
            .IfNone(() => info.Bind(unit => Measured(unit, text, original, around, sign))
                .IfNone(() => Evaluated(text, original).Bind(Hosted)));

        Fin<QuantityValue> Hosted(QuantityValue value)
            => (offered.IsSome && notation is not Notation.Number ? Parsed(notation, Notation.BinaryValue(value).ToString("R", Culture)) : None)
                .Map(Signed).IfNone(() => info.Map(unit => Notation.Converted(value * sign, unit, around: around)).IfNone(value * sign));

        Fin<QuantityValue> Signed(Fin<double> result) => result.Map(value => Notation.DecimalValue(value) * sign);
    }

    private Option<Fin<QuantityValue>> Measured(UnitInfo display, string text, string original, Option<QuantityValue> around, int sign) {
        Type unitType = display.UnitKey.UnitEnumType;
        string alternatives = string.Join('|', UnitAbbreviationsCache.Default.GetAllUnitAbbreviationsForQuantity(unitType, Culture)
            .Concat(UnitAbbreviationsCache.Default.GetAllUnitAbbreviationsForQuantity(unitType, CultureInfo.InvariantCulture)).Select(Plain)
            .Where(static label => label.Length > 0).Distinct(StringComparer.Ordinal).OrderByDescending(static label => label.Length)
            .Select(static label => Superscripts.Replace(Regex.Escape(label), static match =>
                    $@"(?:{match.Value}|\^{string.Concat(match.Value.Select(static digit => digit is '⁻' ? '-' : (char)('0' + char.GetNumericValue(digit))))})")
                .Replace("·", "[·*]", StringComparison.Ordinal))
            .Select(static label => label.StartsWith("1/", StringComparison.Ordinal) ? $"1?{label.AsSpan(1)}" : label));
        string units = alternatives.Length is 0 ? "(?!)" : $"(?:{alternatives})";
        string term = $$"""(?<amount>{{AmountPattern()}}(?:\s+{{RationalPattern}})?|{{RationalPattern}})\s*(?<unit>{{units}})(?![\p{L}_])""";
        string literal = $$"""(?:(?:^|(?<=[(+*/,^=<>!&|;\-]))\s*(?<sign>[+-])\s*)?(?<![\p{L}\p{N}_.]|{{Point}})(?:{{term}})(?:(?:(?<=')-|\s*)(?:{{term}}))*""";
        const RegexOptions Options = RegexOptions.CultureInvariant | RegexOptions.IgnoreCase;
        MatchCollection matches = Regex.Matches(text, literal, Options);
        return matches switch {
            [{ Index: 0 } entire] when entire.Length == text.Length => Some(Measurement(entire, display, original, around, sign)),
            _ when (matches.Count is 0 || (matches is [var last] && last.Groups["unit"].Captures.Count is 1))
                && Regex.Match(text, $$"""(?<![\p{L}_]){{units}}$""", Options) is { Success: true, Index: > 0 } suffix
                => Some(from value in Evaluated(text[..suffix.Index], original)
                        from unit in MatchedUnit(display, suffix.Value).ToFin(Fault.Of(EditingReason.Unreadable, original))
                        select Notation.Converted(value * sign, unit, around: around)),
            { Count: > 0 } => Some(Compound()),
            _ => None,
        };

        Fin<QuantityValue> Compound()
            => from fragments in toSeq(matches).TraverseM(match =>
                       from based in Measurement(match, display, original, around, direction: 1)
                       let shown = Notation.BinaryValue(Notation.Converted(based, display, fromBase: true, around: around))
                       from value in Finite(shown, original)
                       select (match.Index, match.Length, Name: string.Create(CultureInfo.InvariantCulture, $"quantity{match.Index}"), Value: value)).As()
               let expression = Substituted(text, fragments.Map(static atom => (atom.Index, atom.Length, atom.Name)))
               let parameters = s_constants.Concat(fragments.Select(static atom => KeyValuePair.Create(atom.Name, (object?)atom.Value)))
                   .ToFrozenDictionary(StringComparer.OrdinalIgnoreCase)
               from result in Evaluated(expression, original, parameters)
               select Notation.Converted(result * sign, display, around: around);
    }

    private Fin<QuantityValue> Measurement(Match match, UnitInfo display, string original, Option<QuantityValue> around, int direction) {
        CaptureCollection amounts = match.Groups["amount"].Captures;
        int sign = match.Groups["sign"].ValueSpan is ['-'] ? -direction : direction;
        return toSeq(amounts).Zip(toSeq(match.Groups["unit"].Captures)).FoldM(QuantityValue.Zero, (sum, part) => Added(sum, part.First.Value, part.Second.Value)).As();

        Fin<QuantityValue> Added(QuantityValue sum, string amount, string label)
            => from unit in MatchedUnit(display, label).ToFin(Fault.Of(EditingReason.Unreadable, original))
               from valid in Fault.Unless(amounts.Count is 1 || around.IsSome || Notation.Additive(unit), EditingReason.Unreadable, original)
               from value in Evaluated(amount, original)
               select sum + Notation.Converted(value * sign, unit, around: around.Map(at => at + sum));
    }

    private Option<UnitInfo> MatchedUnit(UnitInfo display, string token)
        => UnitParser.Default.TryGetUnitFromAbbreviation(display.QuantityInfo.QuantityType, token is ['/', ..] ? $"1{token}" : token, Culture, out UnitInfo? matched)
            ? Some(matched) : None;

    // --- [EXPRESSIONS]

    private Fin<QuantityValue> Evaluated(string text, string original, FrozenDictionary<string, object?>? parameters = null) {
        Seq<(Match Match, bool TopLevel, bool InCall)> tokens = Lexemes(text);
        return from valid in Fault.Unless(Culture.NumberFormat.NumberDecimalSeparator is "." || tokens.ForAll(static token => !token.Match.Groups["dot"].Success),
                   EditingReason.Unreadable, original)
               let expression = Substituted(text, tokens.Map(token => (token.Match.Index, token.Match.Length, Normalize(token.Match, token.InCall))))
                   .Replace('×', '*').Replace('·', '*').Replace('÷', '/').Replace("^", "**", StringComparison.Ordinal)
               from amount in QuantityValue.TryParse(expression, NumberStyles.Float, CultureInfo.InvariantCulture, out QuantityValue literal)
                   ? literal : EvaluateNCalc(expression, original, parameters ?? s_constants)
               select amount;

        string Normalize(Match match, bool inCall) {
            Group number = match.Groups["number"];
            Group fraction = match.Groups["fraction"];
            return (number.Success, fraction.Success, match.Groups["separator"].Success) switch {
                (true, true, _) => $"({InvariantNumber(number.Value, inCall)}+{fraction.Value})",
                (true, _, _) => InvariantNumber(number.Value, inCall),
                (_, _, true) => ",",
                _ => match.Value,
            };
        }
    }

    private static Fin<QuantityValue> EvaluateNCalc(string expression, string original, FrozenDictionary<string, object?> parameters)
        => Try.lift(() => new Expression(expression, s_expressionConfig, new ExpressionContext(parameters), CultureInfo.InvariantCulture).Evaluate(CancellationToken.None))
            .Run()
            .MapFail(error => error.ToException() switch {
                OverflowException or DivideByZeroException or NCalcEvaluationException { InnerException: OverflowException or DivideByZeroException }
                    => Fault.Of(EditingReason.Range, original, inner: error),
                _ => Fault.Of(EditingReason.Unreadable, original, inner: error),
            })
            .Bind<QuantityValue>(evaluated => evaluated switch {
                double number => Notation.DecimalValue(Notation.Shortest(number)),
                float number => Notation.DecimalValue(number),
                sbyte or byte or short or ushort or int or uint or long or ulong or decimal => new QuantityValue(Convert.ToDecimal(evaluated, CultureInfo.InvariantCulture)),
                BigInteger number => new QuantityValue(number),
                _ => Fault.Of(EditingReason.Unreadable, original),
            });

    private string InvariantNumber(string text, bool inCall) {
        NumberFormatInfo format = Culture.NumberFormat;
        string group = format.NumberGroupSeparator;
        string point = format.NumberDecimalSeparator;
        string ungrouped = string.Equals(group, point, StringComparison.Ordinal) ? text : Replaced(text, group,
            inCall && string.Equals(group, Culture.TextInfo.ListSeparator, StringComparison.Ordinal) ? "," : "");
        return string.Join(',', Replaced(ungrouped, point, ".").Split(',').Select(static number =>
            number.AsSpan().IndexOfAny(".eE") < 0 ? $"{number}.0" : number));
    }

    private Seq<(Match Match, bool TopLevel, bool InCall)> Lexemes(string text) {
        string separator = Regex.Escape(Culture.TextInfo.ListSeparator);
        string number = $$"""(?<![\p{L}\p{N}_.])(?<number>{{AmountPattern()}})(?!\p{L})(?:\s+(?<fraction>{{RationalPattern}}))?""";
        string pattern = $$"""(?<call>[\p{L}_][\p{L}\p{N}_]*\s*\()|{{number}}|(?<separator>{{separator}})|(?<dot>\.)|[()]""";
        return toSeq(Regex.Matches(text, pattern, RegexOptions.CultureInvariant))
            .Fold((Scopes: default(Stck<bool>), Tokens: Seq<(Match, bool, bool)>()), static (held, token) => (
                token.Groups["call"].Success ? held.Scopes.Push(value: true) : token.ValueSpan switch {
                    ['('] => held.Scopes.Push(value: false),
                    [')'] => held.Scopes.TryPop().Stack,
                    _ => held.Scopes,
                }, held.Tokens.Add((token, held.Scopes.IsEmpty, held.Scopes.TryPeek().Exists(identity))))).Tokens;
    }

    // --- [TEXT]

    private string Point => Regex.Escape(Culture.NumberFormat.NumberDecimalSeparator);

    private string RationalPattern => $"[0-9]+/[0-9]+(?![0-9]|{Point}[0-9])";

    private string AmountPattern() {
        NumberFormatInfo format = Culture.NumberFormat;
        string separator = Regex.Escape(format.NumberGroupSeparator);
        int[] sizes = format.NumberGroupSizes;
        string integral = separator.Length is 0 || string.Equals(separator, Point, StringComparison.Ordinal) || sizes is [] or [0]
            ? "[0-9]+" : Grouped();
        return $"(?:{integral}(?:{Point}[0-9]*)?|{Point}[0-9]+)(?:[eE][+-]?[0-9]+)?(?![0-9])";

        string Grouped() {
            (string suffix, Seq<string> patterns) = sizes.TakeWhile(static size => size > 0)
                .Aggregate((Suffix: "", Patterns: Seq<string>()), (held, size) => (
                    separator + Digits(size) + held.Suffix, held.Suffix.Length is 0 ? held.Patterns : held.Patterns.Add(Leading(size) + held.Suffix)));
            string largest = sizes[^1] is 0 ? "[0-9]+" : $"{Leading(sizes[^1])}(?:{separator}{Digits(sizes[^1])})*";
            return $"(?:{largest}{suffix}|{string.Join('|', patterns.Rev().Add("[0-9]+"))})";
        }

        static string Leading(int size) => string.Create(CultureInfo.InvariantCulture, $"[0-9]{{1,{size}}}");
        static string Digits(int size) => string.Create(CultureInfo.InvariantCulture, $"[0-9]{{{size}}}");
    }

    private static string Substituted(string text, IEnumerable<(int Index, int Length, string Value)> fragments) {
        (int cursor, Seq<string> pieces) = fragments.Aggregate((Cursor: 0, Parts: Seq<string>()), (held, fragment) => (
            fragment.Index + fragment.Length, held.Parts.Add(string.Concat(text.AsSpan(held.Cursor, fragment.Index - held.Cursor), fragment.Value))));
        return string.Concat(pieces.Add(text[cursor..]));
    }

    private string Plain(string text) {
        NumberFormatInfo format = Culture.NumberFormat;
        string signed = Replaced(Replaced(text, format.NegativeSign, "-"), format.PositiveSign, "+");
        return LocalCharacters.Replace(Replaced(Replaced(signed, format.PercentSymbol, "%"), format.PerMilleSymbol, "‰"), static match => match.ValueSpan[0] switch {
            '−' or '–' => "-",
            '٪' => "%",
            '؉' => "‰",
            '′' => "'",
            '⋅' => "·",
            'μ' => "µ",
            'Δ' => "∆",
            '\u200E' or '\u200F' or '\u061C' => "",
            char digit when CharUnicodeInfo.GetDecimalDigitValue(digit) is >= 0 and var value => ((char)('0' + value)).ToString(),
            _ => match.Value,
        }).Replace('"', '″');
    }

    public static string DecimalDigits(string text)
        => Ascii.IsValid(text) ? text : string.Concat(text.EnumerateRunes().Select(static rune =>
            Rune.GetUnicodeCategory(rune) is UnicodeCategory.DecimalDigitNumber ? ((char)('0' + (int)Rune.GetNumericValue(rune))).ToString() : rune.ToString()));

    private static string Replaced(string text, string before, string after)
        => before.Length is 0 || string.Equals(before, after, StringComparison.Ordinal) ? text : text.Replace(before, after, StringComparison.Ordinal);

    [GeneratedRegex("[^\u0000-\u007F]", RegexOptions.CultureInvariant)]
    private static partial Regex LocalCharacters { get; }

    [GeneratedRegex("(?<=[0-9])\\.(?=[0-9])", RegexOptions.CultureInvariant)]
    private static partial Regex DecimalPoint { get; }

    [GeneratedRegex("⁻?[⁰¹²³⁴⁵⁶⁷⁸⁹]+", RegexOptions.CultureInvariant)]
    private static partial Regex Superscripts { get; }
}
