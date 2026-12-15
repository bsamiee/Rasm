using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;

namespace Rasm.UI.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDomains<TSelf> where TSelf : notnull, IDomains<TSelf> {
    public static abstract Seq<DomainRule<TSelf>> Domains { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Domain<T> where T : notnull {

    // --- [NUMBERS]

    private static readonly ParameterExpression s_held = Expression.Parameter(typeof(T));
    private static readonly ParameterExpression s_current = Expression.Parameter(typeof(Option<T>));
    private static readonly ParameterExpression s_given = Expression.Parameter(typeof(double));
    private static readonly Option<(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written)> s_number = Crossing();
    private static readonly Dimension s_quantity = StateShape.Of<T>() switch {
        StateShape.Value { Dimension: var quantity } => quantity.IfNone(Scale.Free.Dimension),
        StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => Scale.Free.Dimension,
    };

    internal static Option<double> Number(T value) => s_number.Map(number => number.Read(value));

    internal static Option<Fin<T>> Numbered(Option<T> current, double number) => s_number.Map(crossing => crossing.Written(current, number));

    private static Option<(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written)> Crossing()
        => typeof(T) switch {
            { IsEnum: false } number when Type.GetTypeCode(number) is >= TypeCode.SByte and <= TypeCode.Decimal
                => (Reading(Expression.Convert(s_held, typeof(double))), Guarded(Making<T>(Cast(number)))),
            { } quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => (Reading(Expression.Call(((Func<UnitsNet.IQuantity, double>)Based).Method, Expression.Convert(s_held, typeof(UnitsNet.IQuantity)))), Guarded(Unitized)),
            { } span when span == typeof(NodaTime.Duration)
                => (Reading(Expression.Invoke((Expression<Func<NodaTime.Duration, double>>)(static held => held.TotalSeconds), s_held)),
                    Guarded(Making<T>(Expression.Call(((Func<double, NodaTime.Duration>)NodaTime.Duration.FromSeconds).Method, s_given)))),
            { } wrapped => StateShape.Keyed(wrapped)
                .Filter(static keyed => Type.GetTypeCode(keyed.Key) is >= TypeCode.SByte and <= TypeCode.Decimal)
                .Bind(keyed => Optional(wrapped.GetMethod(nameof(Fraction.Validated), BindingFlags.Public | BindingFlags.Static, [keyed.Key]))
                    .Filter(static factory => factory.ReturnType == typeof(Fin<T>))
                    .Map(factory => (
                        Reading(Expression.Convert(Expression.Call(s_held, keyed.Read), typeof(double))),
                        Guarded(Making<Fin<T>>(Expression.Call(factory, Cast(keyed.Key))))))),
        };

    private static Func<T, double> Reading(Expression body) => Expression.Lambda<Func<T, double>>(body, s_held).Compile();

    private static Func<Option<T>, double, TMade> Making<TMade>(Expression body) => Expression.Lambda<Func<Option<T>, double, TMade>>(body, s_current, s_given).Compile();

    private static UnaryExpression Cast(Type target)
        => Type.GetTypeCode(target) switch {
            >= TypeCode.SByte and <= TypeCode.UInt64
                => Expression.ConvertChecked(
                    Expression.Call(((Func<double, MidpointRounding, double>)double.Round).Method, s_given, Expression.Constant(MidpointRounding.ToEven)), target),
            _ => Expression.ConvertChecked(s_given, target),
        };

    private static Func<Option<T>, double, Fin<T>> Guarded(Func<Option<T>, double, T> made)
        => (current, number) => Try.lift(() => made(current, number)).Run().MapFail(_ => Fault.Of(UIReason.Range, number));

    private static Func<Option<T>, double, Fin<T>> Guarded(Func<Option<T>, double, Fin<T>> made)
        => (current, number) => Try.lift(() => made(current, number)).Run().MapFail(_ => Fault.Of(UIReason.Range, number));

    private static double Based(UnitsNet.IQuantity quantity)
        => UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(quantity.UnitKey).ConversionToBase.Evaluate(quantity.Value).ToDouble();

    private static T Unitized(Option<T> current, double number) {
        UnitsNet.UnitInfo unit = current
            .Map(static held => UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(((UnitsNet.IQuantity)held).UnitKey))
            .IfNone(static () => UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(typeof(T)).BaseUnitInfo);
        return (T)unit.From(unit.ConversionFromBase.Evaluate(number));
    }

    // --- [VALUES]

    internal string Written(QuantityFormat format, T value)
        => Number(value)
            .Map(number => format.Write(
                this switch {
                    Measured { Scale: var scale } => scale.Dimension,
                    Any or Offered or Text or File => s_quantity,
                },
                number))
            .IfNone(() => StateShape.Of<T>().Named(value).IfNone(() => string.Create(format.Culture, $"{value}")));

    internal Option<Fin<T>> Nudged(T value, int steps, Gear gear)
        => this switch {
            Measured { Scale: var scale } => Number(value).Bind(number => Numbered(Some(value), scale.Nudged(number, steps, gear))),
            Any or Offered or Text or File => None,
        };

    internal Seq<T> Spread(Option<T> current, int count)
        => this switch {
            Measured { Scale: { Ends: ( > double.NegativeInfinity and var low, < double.PositiveInfinity) } scale }
                => Fraction.Partition(count).Choose(share => Numbered(current, scale.Moved(low, (float)share, Gear.Normal)).Bind(static made => made.ToOption())),
            Measured => [],
            Offered { Items: var items } => Fraction.Partition(count).Choose(share => items.At((int)float.Round((float)share * int.Max(items.Count - 1, 0), MidpointRounding.ToEven))).Distinct(),
            Any or Text or File => [],
        };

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

public sealed record DomainRule<TState> where TState : notnull {
    internal DomainRule(Key key, Func<TState, object> domain) => (Key, Domain) = (key, domain);

    internal Key Key { get; }
    internal Func<TState, object> Domain { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Domain {
    public static Option<double> Number<T>(T value) where T : notnull => Domain<T>.Number(value);

    public static Option<Fin<T>> Numbered<T>(Option<T> current, double number) where T : notnull => Domain<T>.Numbered(current, number);
}

public static class DomainRule {
    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Scale> scale) where TState : notnull where T : notnull
        => new(Property.Keyed(member), state => new Domain<T>.Measured(scale(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => new(Property.Keyed(member), state => new Domain<T>.Offered(offered(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, Option<T>>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => new(Property.Keyed(member), state => new Domain<Option<T>>.Offered([None, .. offered(state).Map(Some)]));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, TextRules> text) where TState : notnull where T : notnull
        => new(Property.Keyed(member), state => new Domain<T>.Text(text(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, FileRules> file) where TState : notnull where T : notnull
        => new(Property.Keyed(member), state => new Domain<T>.File(file(state)));

    public static Seq<DomainRule<TState>> Each<TState, TMember, T>(Expression<Func<TState, TMember>> member, Func<TState, Scale> scale, params Seq<Expression<Func<TMember, T>>> channels)
        where TState : notnull where T : notnull => channels.Map(channel => Of(Expression.Lambda<Func<TState, T>>(Grafted(channel.Body, member.Body), member.Parameters), scale));

    private static Expression Grafted(Expression channel, Expression member)
        => channel switch {
            MemberExpression { Expression: { } owner } link => link.Update(Grafted(owner, member)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked } unary => unary.Update(Grafted(unary.Operand, member)),
            ParameterExpression => member,
            _ => channel,
        };
}
