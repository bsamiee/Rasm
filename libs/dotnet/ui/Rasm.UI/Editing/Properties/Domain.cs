using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Thinktecture.Internal;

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
    private static readonly Option<(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written)> s_number = Numbered();
    private static readonly Quantity s_quantity = StateShape.Of<T>() switch {
        StateShape.Value { Quantity: var quantity } => quantity.IfNone(Scale.Free.Quantity),
        StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Optional => Scale.Free.Quantity,
    };
    private static readonly Func<T, Option<string>> s_named = StateShape.Of<T>() switch {
        StateShape.Choice { Items: var items } => value => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name),
        StateShape.Cases { Of: var cases } => value => cases.Find(held => held.Shape.Type == value.GetType()).Map(static held => held.Name),
        StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional => static _ => None,
    };

    private static Option<(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written)> Numbered()
        => (typeof(T), MetadataLookup.Find(typeof(T))) switch {
            ( { IsEnum: false } number, _) when Type.GetTypeCode(number) is >= TypeCode.SByte and <= TypeCode.Decimal
                => (Reading(Expression.Convert(s_held, typeof(double))), Guarded(Making<T>(Cast(number)))),
            ( { } wrapped, Metadata.Keyed.ValueObject { KeyType: var key, ConvertToKeyExpression: var keyed })
                when Type.GetTypeCode(key) is >= TypeCode.SByte and <= TypeCode.Decimal
                && wrapped.GetMethod(nameof(Fraction.Validated), BindingFlags.Public | BindingFlags.Static, [key]) is { } factory && factory.ReturnType == typeof(Fin<T>)
                => (Reading(Expression.Convert(Expression.Invoke(keyed, s_held), typeof(double))), Checked(Making<Fin<T>>(Expression.Call(factory, Cast(key))))),
            ( { } quantity, _) when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => (Reading(Expression.Call(((Func<UnitsNet.IQuantity, double>)Based).Method, Expression.Convert(s_held, typeof(UnitsNet.IQuantity)))), Guarded(Unitized)),
            ( { } span, _) when span == typeof(NodaTime.Duration)
                => (Reading(Expression.Property(s_held, nameof(NodaTime.Duration.TotalSeconds))),
                    Guarded(Making<T>(Expression.Call(((Func<double, NodaTime.Duration>)NodaTime.Duration.FromSeconds).Method, s_given)))),
            _ => None,
        };

    private static Func<T, double> Reading(Expression body) => Expression.Lambda<Func<T, double>>(body, s_held).Compile();

    private static Func<Option<T>, double, TMade> Making<TMade>(Expression body) => Expression.Lambda<Func<Option<T>, double, TMade>>(body, s_current, s_given).Compile();

    private static Expression Cast(Type target)
        => Type.GetTypeCode(target) switch {
            >= TypeCode.SByte and <= TypeCode.UInt64
                => Expression.ConvertChecked(
                    Expression.Call(((Func<double, MidpointRounding, double>)double.Round).Method, s_given, Expression.Constant(MidpointRounding.ToEven)), target),
            _ => Expression.ConvertChecked(s_given, target),
        };

    private static Func<Option<T>, double, Fin<T>> Guarded(Func<Option<T>, double, T> made)
        => (current, number) => Try.lift(() => made(current, number)).Run().MapFail(_ => Fault.Of(UIReason.Range, number));

    private static Func<Option<T>, double, Fin<T>> Checked(Func<Option<T>, double, Fin<T>> made)
        => (current, number) => Try.lift(() => made(current, number)).Run().MapFail(_ => Fault.Of(UIReason.Range, number)).Bind(static held => held);

    private static double Based(UnitsNet.IQuantity quantity) => UnitsNet.QuantityInfoExtensions.ConvertValueToBaseUnit(quantity.QuantityInfo[quantity.UnitKey], quantity.Value).ToDouble();

    private static T Unitized(Option<T> current, double number) {
        UnitsNet.UnitInfo unit = current
            .Map(static held => (UnitsNet.IQuantity)held)
            .Map(static held => held.QuantityInfo[held.UnitKey])
            .IfNone(static () => UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(typeof(T)).BaseUnitInfo);
        return (T)unit.From(UnitsNet.QuantityInfoExtensions.ConvertValueFromBaseUnit(unit, number));
    }

    // --- [VALUES]

    internal string Written(QuantityFormat format, T value)
        => s_number
            .Map(number => format.Write(
                this switch {
                    Measured { Scale.Quantity: var quantity } => quantity,
                    Any or Offered or Text or File => s_quantity,
                },
                number.Read(value)))
            .IfNone(() => s_named(value).IfNone(() => string.Create(format.Culture, $"{value}")));

    internal Option<Fin<T>> Nudged(T value, int steps, Gear gear)
        => this switch {
            Measured { Scale: var scale } => s_number.Map(number => number.Written(Some(value), scale.Nudged(number.Read(value), steps, gear))),
            Any or Offered or Text or File => None,
        };

    internal Seq<T> Spread(Option<T> current, int count)
        => this switch {
            Measured { Scale: { Ends: ( > double.NegativeInfinity and var low, < double.PositiveInfinity) } scale } => s_number.ToSeq().Bind(number =>
                Fraction.Partition(count).Choose(share => number.Written(current, scale.Moved(low, (float)share, Gear.Normal)).ToOption())),
            Measured => [],
            Offered { Items: var items } => Fraction.Partition(count).Choose(share => items.At((int)float.Round((float)share * int.Max(items.Count - 1, 0)))).Distinct(),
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
    public static readonly FileChoice Open = new(), Save = new(), Folder = new();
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
        where TState : notnull where T : notnull
        => channels.Map(channel => Of(Expression.Lambda<Func<TState, T>>(Grafted(channel.Body, member.Body), member.Parameters), scale));

    private static Expression Grafted(Expression channel, Expression member)
        => channel switch {
            MemberExpression { Expression: { } owner } link => link.Update(Grafted(owner, member)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked } unary => unary.Update(Grafted(unary.Operand, member)),
            ParameterExpression => member,
            _ => channel,
        };
}
