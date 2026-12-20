using System.Globalization;
using System.Linq.Expressions;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Skia.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDomains {
    internal Option<Domain<T>> Ruled<T>(Key key) where T : notnull;
}

public interface IDomains<TSelf> : IDomains where TSelf : notnull, IDomains<TSelf> {
    public static abstract Seq<DomainRule<TSelf>> Domains { get; }

    Option<Domain<T>> IDomains.Ruled<T>(Key key)
        => this is TSelf self ? TSelf.Domains.Find(rule => rule.Key == key).Bind(rule => rule is DomainRule<TSelf, T> typed ? Some(typed.Domain(self)) : None) : None;
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Domain<T> where T : notnull {

    // --- [NUMBERS]

    private static readonly bool s_exact = !typeof(T).IsEnum && Type.GetTypeCode(typeof(T)) is (>= TypeCode.SByte and <= TypeCode.UInt64) or TypeCode.Decimal;

    private static readonly Notation s_quantity = StateShape.Of<T>() switch {
        StateShape.Value { Notation: var quantity } => quantity.IfNone(Scale.Free.Notation),
        StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => Scale.Free.Notation,
    };

    internal static Option<Crossing<T>> Crossed { get; } = typeof(T) switch {
        { IsEnum: false } number when Type.GetTypeCode(number) is >= TypeCode.SByte and <= TypeCode.Decimal
            => new Crossing<T>(
                static held => held is IConvertible convertible ? convertible.ToDouble(CultureInfo.InvariantCulture) : double.NaN,
                static (_, given) => Guarded(given, () => Typed(Convert.ChangeType(Type.GetTypeCode(typeof(T)) switch {
                    >= TypeCode.SByte and <= TypeCode.UInt64 => double.Round(given, MidpointRounding.ToEven),
                    _ => given,
                }, typeof(T), CultureInfo.InvariantCulture)))),
        var quantity when quantity.IsAssignableTo(typeof(IQuantity))
            => new Crossing<T>(static held => held is IQuantity measured
                ? UnitConverter.Default.ConvertValue(measured.Value, measured.UnitKey, measured.GetQuantityInfo().BaseUnitInfo.UnitKey).ToDouble() : double.NaN,
                static (current, given) => Guarded(given, () => Unitized(current, given))),
        var span when span == typeof(NodaTime.Duration)
            => new Crossing<T>(static held => held is NodaTime.Duration duration ? duration.TotalSeconds
                : double.NaN, static (_, given) => Guarded(given, () => Typed(NodaTime.Duration.FromSeconds(given)))),
        _ => StateShape.KeyedType(typeof(T)).Bind(static keyType => StateShape.Of(keyType).Read(new Keying())),
    };

    internal static Option<double> Number(T value) => Crossed.Map(number => number.Read(value));

    internal static Option<Fin<T>> Numbered(Option<T> current, double number) => Crossed.Map(crossing => crossing.Written(current, number));

    internal static Option<Fin<T>> Literal(Notation notation, CultureInfo culture, string text)
        => s_exact && notation is Notation.Number number
            && decimal.TryParse(number.Bare(text.Trim()), NumberStyles.Number | NumberStyles.AllowExponent, culture, out decimal exact)
            ? Some(Try.lift(() => Typed(Convert.ChangeType(exact, typeof(T), culture))).Run()
                .MapFail(error => Fault.Of(SkiaReason.Range, text, inner: error)))
            : None;

    internal static Option<string> WrittenLiteral(Notation notation, CultureInfo culture, T value)
        => s_exact && notation is Notation.Number number && value is IConvertible convertible
            ? Some(string.Concat(number.Signed && convertible.ToDecimal(culture) > 0m ? culture.NumberFormat.PositiveSign : "",
                convertible.ToString(culture), number.Suffix))
            : None;

    private static Fin<T> Guarded(double given, Func<Fin<T>> made) => Try.lift(made).Run().MapFail(_ => Fault.Of(SkiaReason.Range, given));

    private static Fin<T> Typed(object made) => made is T held ? held : Fault.Of(SkiaReason.Derived, made);

    private static Fin<T> Unitized(Option<T> current, double number) {
        UnitsNetSetup setup = UnitsNetSetup.Default;
        UnitInfo unit = current.Bind(static held => held is IQuantity measured ? Some(measured.GetUnitInfo()) : None)
            .IfNone(() => setup.Quantities.GetQuantityInfo(typeof(T)).BaseUnitInfo);
        return Typed(unit.From(setup.UnitConverter.ConvertValue(number, unit.QuantityInfo.BaseUnitInfo.UnitKey, unit.UnitKey)));
    }

    private sealed record Keying : IShapeReader<Option<Crossing<T>>> {
        public Option<Crossing<T>> Read<TKey>() where TKey : notnull
            => from inner in Domain<TKey>.Crossed
               from keys in StateShape.Keys<T, TKey>()
               select new Crossing<T>(value => inner.Read(keys.ToKey(value)), (current, given) =>
                   inner.Written(current.Map(keys.ToKey), given).Bind(keys.FromKey).MapFail(error => Fault.Of(SkiaReason.Range, given, inner: error)));
    }

    // --- [VALUES]

    public string Written(QuantityFormat format, T value)
        => Number(value)
            .Map(number => format.Write(
                this switch {
                    Measured { Scale: var scale } => scale.Notation,
                    Any or Offered or Text or File => s_quantity,
                },
                number))
            .IfNone(() => StateShape.Of<T>().Named(value).IfNone(() => string.Create(format.Culture, $"{value}")));

    public Fin<T> Admitted(T value) {
        (T at, Option<Error> refusal) = Nearest(value);
        return refusal.Match<Fin<T>>(Some: static error => error, None: () => at);
    }

    public Fin<T> Admitted(T value, QuantityFormat format)
        => Admitted(value).MapFail(refusal => this switch {
            Measured { Scale: var scale } => scale.Extent(format).Map(extent => Error.New(refusal.Code, $"{refusal.Message}. {extent}", refusal)).IfNone(refusal),
            Any or Offered or Text or File => refusal,
        });

    public (T At, Option<Error> Refusal) Nearest(T value)
        => this switch {
            Measured { Scale: var scale } => Number(value)
                .Map(number => (Number: number, Stop: scale.Nearest(number)))
                .Map(held => (held.Stop.At.Equals(held.Number) ? value : Numbered(Some(value), held.Stop.At).Bind(static made => made.ToOption()).IfNone(value), held.Stop.Refusal))
                .IfNone((value, Option<Error>.None)),
            Offered { Items: var items } => (value, items.Exists(item => item.Equals(value)) ? None : Some<Error>(Fault.Of(SkiaReason.Missing, value))),
            Any or Text or File => (value, None),
        };

    internal Option<double> Times(double factor)
        => this switch {
            Measured { Scale.Notation: var dimension } when dimension.Raised(factor) is not 1d and var times => Some(times),
            Measured or Any or Offered or Text or File => None,
        };

    internal Domain<T> Rescaled(double times)
        => this switch {
            Measured { Scale: var scale } => new Measured(scale.Rescaled(times)),
            Any or Offered or Text or File => this,
        };

    internal static Fin<T> Multiplied(T value, double times) => Number(value).Bind(number => Numbered(Some(value), number * times)).ToFin(Fault.Of(SkiaReason.Derived, value)).Bind(static made => made);

    internal Seq<(Landmark Mark, T Value)> Marked(Option<T> current)
        => this switch {
            Measured { Scale: var scale } => scale.Landmarks.Choose(mark => Numbered(current, mark.At).Bind(static made => made.ToOption()).Map(value => (mark, value))),
            Any or Offered or Text or File => [],
        };

    public Option<Landmark> LandmarkAt(T value)
        => this switch {
            Measured { Scale: var scale } => Number(value).Bind(scale.LandmarkAt),
            Any or Offered or Text or File => None,
        };

    internal Option<Fin<T>> Nudged(T value, int steps, Gear gear)
        => this switch {
            Measured { Scale: var scale } => Number(value).Bind(number => Numbered(Some(value), scale.Nudged(number, steps, gear))),
            Any or Offered or Text or File => None,
        };

    internal Seq<T> Spread(Option<T> current, int count, bool centered = false) {
        Seq<double> shares = toSeq(Enumerable.Range(0, int.Max(0, count)))
            .Map(index => centered ? (index + 0.5d) / count : index / double.Max(1d, count - 1));
        return this switch {
            Measured { Scale: var scale } when scale.Usual.IfNone(scale.Ends) is var range && double.IsFinite(range.Low) && double.IsFinite(range.High)
                => scale.Sampled(range, shares, centered).Choose(value => Numbered(current, value).Bind(static made => made.ToOption())),
            Offered { Items: { IsEmpty: false } items }
                => shares.Map(share => items[(int)double.Round(share * (items.Count - 1), MidpointRounding.ToEven)]).Distinct(),
            Measured or Offered or Any or Text or File => [],
        };
    }

    // --- [CASES]

    public sealed record Any : Domain<T>;

    public sealed record Measured(Scale Scale) : Domain<T>;

    public sealed record Offered(Seq<T> Items) : Domain<T>;

    public sealed record Text(TextRules Rules) : Domain<T>;

    public sealed record File(FileRules Rules) : Domain<T>;
}

public sealed record TextRules {
    public int Lines { get; init; } = 1;
    public Option<int> Length { get; init; }
    public Option<string> Placeholder { get; init; }
    public bool Secret { get; init; }
    public Option<string> Language { get; init; }
    public Seq<string> Suggestions { get; init; }
}

[SmartEnum]
public sealed partial class FileChoice {
    public static readonly FileChoice Open = new();
    public static readonly FileChoice Save = new();
    public static readonly FileChoice Folder = new();
}

public sealed record FileRules(FileChoice Choice) {
    public Seq<(string Name, Seq<string> Extensions)> Kinds { get; init; }
}

internal sealed record Crossing<T>(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written) where T : notnull;

public abstract record DomainRule<TState> where TState : notnull {
    private protected DomainRule(Key key) => Key = key;

    internal Key Key { get; }
}

internal sealed record DomainRule<TState, T> : DomainRule<TState> where TState : notnull where T : notnull {
    internal DomainRule(Key key, Func<TState, Domain<T>> domain) : base(key) => Domain = domain;

    internal Func<TState, Domain<T>> Domain { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Domain {
    public static Option<double> Number<T>(T value) where T : notnull => Domain<T>.Number(value);

    public static Option<Fin<T>> Numbered<T>(Option<T> current, double number) where T : notnull => Domain<T>.Numbered(current, number);
}

public static class DomainRule {
    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Scale> scale) where TState : notnull where T : notnull
        => new DomainRule<TState, T>(Property.Keyed(member), state => new Domain<T>.Measured(scale(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => new DomainRule<TState, T>(Property.Keyed(member), state => new Domain<T>.Offered(offered(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, Option<T>>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => new DomainRule<TState, Option<T>>(Property.Keyed(member), state => new Domain<Option<T>>.Offered([None, .. offered(state).Map(Some)]));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, TextRules> text) where TState : notnull where T : notnull
        => new DomainRule<TState, T>(Property.Keyed(member), state => new Domain<T>.Text(text(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, FileRules> file) where TState : notnull where T : notnull
        => new DomainRule<TState, T>(Property.Keyed(member), state => new Domain<T>.File(file(state)));

    public static Seq<DomainRule<TState>> Each<TState, TMember, T>(Expression<Func<TState, TMember>> member,
        Func<TState, Scale> scale, params Seq<Expression<Func<TMember, T>>> channels)
        where TState : notnull where T : notnull => channels.Map(channel => Of(Expression.Lambda<Func<TState, T>>(Grafted(channel.Body, member.Body), member.Parameters), scale));

    private static Expression Grafted(Expression channel, Expression member)
        => channel switch {
            MemberExpression { Expression: { } owner } link => link.Update(Grafted(owner, member)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked } unary => unary.Update(Grafted(unary.Operand, member)),
            ParameterExpression => member,
            _ => channel,
        };
}
