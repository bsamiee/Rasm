using System.ComponentModel;
using System.Globalization;
using System.Linq.Expressions;
using LanguageExt.ClassInstances;
using PolyType.Abstractions;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDomains {
    internal Option<string> Title => None;

    internal Option<Domain<T>> Ruled<T>(Key key) where T : notnull;

    internal Seq<T> Choices<T>() where T : notnull => [];
}

public interface IDomains<TSelf> : IDomains where TSelf : notnull, IDomains<TSelf> {
    public static virtual Seq<DomainRule<TSelf>> Domains => [];

    private static FrozenDictionary<Key, DomainRule<TSelf>> Rules { get; } =
        TSelf.Domains.AsEnumerable().DistinctBy(static rule => rule.Key).ToFrozenDictionary(static rule => rule.Key);

    Option<Domain<T>> IDomains.Ruled<T>(Key key)
        => this is TSelf self && Rules.TryGetValue(key, out DomainRule<TSelf>? rule) && rule is DomainRule<TSelf, T> typed ? Some(typed.Domain(self)) : None;
}

[Description("A type people pick a value of by name and then change. A member that holds one, or may hold one, offers its named values with the settings of the one in use below them")]
public interface INamedValues<TSelf> : IDomains<TSelf> where TSelf : notnull, INamedValues<TSelf> {
    public static abstract Seq<(string Name, TSelf Value)> NamedValues { get; }

    [Description("Name of a value that goes before the one it is offered by, as of a part that does nothing")]
    public static virtual Option<string> Described(TSelf value) => None;

    Option<string> IDomains.Title
        => this is TSelf held ? TSelf.Described(held) || TSelf.NamedValues.Find(named => named.Value.Equals(held)).Map(static named => named.Name) : None;

    Seq<T> IDomains.Choices<T>()
        => toSeq((Seq<object>(Option<TSelf>.None) + TSelf.NamedValues.Bind(static named => Seq<object>(named.Value, Some(named.Value)))).OfType<T>());
}

public closed record Domain<T> where T : notnull {
    public sealed record Any : Domain<T>;

    public sealed record Measured(Scale Scale) : Domain<T>;

    public sealed record Offered(Seq<T> Items) : Domain<T> {
        [Description("Takes any other value as well, where the items are values to start from")]
        public bool Open { get; init; }
    }

    public sealed record Text(TextRules Rules) : Domain<T>;

    public sealed record File(FileRules Rules) : Domain<T>;

    private sealed record Keying : IShapeReader<Option<Crossing<T>>> {
        public Option<Crossing<T>> Read<TKey>() where TKey : notnull
            => from inner in Domain<TKey>.Crossed
               from keys in StateShape.Keys<T, TKey>()
               select new Crossing<T>(
                   value => inner.Read(keys.ToKey(value)),
                   (current, given) => inner.Written(current.Map(keys.ToKey), given).Bind(keys.FromKey)
                       .MapFail(error => Fault.Of(EditingReason.Range, given, inner: error))) {
                   Literal = inner.Literal.Map<(Func<Notation.Number, CultureInfo, string, Option<Fin<T>>>, Func<Notation.Number, CultureInfo, T, string>)>(literal => (
                       (number, culture, text) => literal.Parse(number, culture, text).Map(parsed => parsed.Bind(keys.FromKey)
                           .MapFail(error => Fault.Of(EditingReason.Range, text, inner: error))),
                       (number, culture, value) => literal.Format(number, culture, keys.ToKey(value)))),
               };
    }

    private sealed record Driving : IShapeReader<Option<Crossing<T>>> {
        public Option<Crossing<T>> Read<TInner>() where TInner : notnull
            => Domain<TInner>.Crossed.Map(static inner => new Crossing<T>(
                value => value is Driven<TInner> held ? inner.Read(held.Value) : double.NaN,
                (current, given) => {
                    Option<Driven<TInner>> held = current.Bind(static value => value is Driven<TInner> driven ? Some(driven) : None);
                    return inner.Written(held.Map(static driven => driven.Value), given).Bind(made => Typed(held.Map(driven => driven.Hold(made)).IfNone(() => made)));
                }));
    }

    private sealed record Present(Domain<T> Holder, T Value, QuantityFormat Format) : IShapeReader<Option<string>> {
        public Option<string> Read<TInner>() where TInner : notnull
            => Value is Option<TInner> held
                ? held.Bind(inner => Holder.Measure.Map<Domain<TInner>>(static scale => new Domain<TInner>.Measured(scale))
                    .IfNone(static () => new Domain<TInner>.Any()).Worded(Format, inner))
                : None;
    }

    private sealed record Stopped(Scale Scale, T Value) : IShapeReader<(T At, Option<Error> Refusal)> {
        public (T At, Option<Error> Refusal) Read<TInner>() where TInner : notnull
            => Value is Option<TInner> held
                ? held.Map(inner => new Domain<TInner>.Measured(Scale).Nearest(inner)).Map(near => (Some(near.At) is T made ? made : Value, near.Refusal))
                    .IfNone((Value, Option<Error>.None))
                : (Value, None);
    }

    private static readonly Notation s_quantity = StateShape.Of<T>() switch {
        StateShape.Value { Notation: var quantity } => quantity.IfNone(Scale.Free.Notation),
        StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => Scale.Free.Notation,
    };

    internal static Option<Crossing<T>> Crossed { get; } = typeof(T) switch {
        { IsEnum: false } number when Type.GetTypeCode(number) is >= TypeCode.SByte and <= TypeCode.Decimal and var code =>
            new Crossing<T>(
                static held => Convert.ToDouble(held, CultureInfo.InvariantCulture),
                (_, given) => Guarded(given, () => Typed(Convert.ChangeType(
                    code <= TypeCode.UInt64 ? double.Round(given, MidpointRounding.ToEven) : given, typeof(T), CultureInfo.InvariantCulture)))) {
                Literal = code is <= TypeCode.UInt64 or TypeCode.Decimal
                    ? Some<(Func<Notation.Number, CultureInfo, string, Option<Fin<T>>>, Func<Notation.Number, CultureInfo, T, string>)>((
                        static (notation, culture, text) => decimal.TryParse(notation.Bare(text.Trim()), NumberStyles.Number | NumberStyles.AllowExponent, culture, out decimal parsed)
                            ? Some(Try.lift(() => Typed(Convert.ChangeType(parsed, typeof(T), culture))).Run().MapFail(error => Fault.Of(EditingReason.Range, text, inner: error)))
                            : None,
                        static (notation, culture, value) => string.Concat(
                            notation.Signed && Convert.ToDecimal(value, culture) > 0m ? culture.NumberFormat.PositiveSign : "", culture.WithDigits(string.Create(culture, $"{value}")), notation.Suffix)))
                    : None,
            },
        var quantity when quantity.IsAssignableTo(typeof(IQuantity))
            => new Crossing<T>(
                static held => held is IQuantity measured
                    ? UnitConverter.Default.ConvertValue(measured.Value, measured.UnitKey, measured.GetQuantityInfo().BaseUnitInfo.UnitKey).ToDouble()
                    : double.NaN,
                static (current, given) => Guarded(given, () => {
                    UnitsNetSetup setup = UnitsNetSetup.Default;
                    UnitInfo unit = current.Bind(static held => held is IQuantity measured ? Some(measured.GetUnitInfo()) : None)
                        .IfNone(() => setup.Quantities.GetQuantityInfo(typeof(T)).BaseUnitInfo);
                    return Typed(unit.From(setup.UnitConverter.ConvertValue(given, unit.QuantityInfo.BaseUnitInfo.UnitKey, unit.UnitKey)));
                })),
        var span when span == typeof(NodaTime.Duration)
            => new Crossing<T>(
                static held => held is NodaTime.Duration duration ? duration.TotalSeconds : double.NaN,
                static (_, given) => Guarded(given, () => Typed(NodaTime.Duration.FromSeconds(given)))),
        var driven when DrivenValues.InnerShape(driven) is { IsSome: true } inner => inner.Bind(static shape => shape.Read(new Driving())),
        _ => (StateShape.KeyedType(typeof(T)).Map(StateShape.Of)
                || (StateShape.Of<T>() is StateShape.Value { Source: ISurrogateTypeShape { SurrogateType: var surrogate } } && surrogate.Type != typeof(T)
                    ? Some(StateShape.Of(surrogate)) : None))
            .Bind(static key => key.Read(new Keying())),
    };

    public Seq<Driver> Drivers { get; init; }

    // --- [NUMBERS]

    internal static Option<double> Number(T value) => Crossed.Map(number => number.Read(value));

    internal static Option<Fin<T>> Numbered(Option<T> current, double number) => Crossed.Map(crossing => crossing.Written(current, number));

    internal static Option<Fin<T>> Literal(Notation notation, CultureInfo culture, string text)
        => notation is Notation.Number number ? Crossed.Bind(crossing => crossing.Literal.Bind(literal => literal.Parse(number, culture, text))) : None;

    internal static Option<string> WrittenLiteral(Notation notation, CultureInfo culture, T value)
        => notation is Notation.Number number ? Crossed.Bind(crossing => crossing.Literal.Map(literal => literal.Format(number, culture, value))) : None;

    private static Fin<T> Guarded(double given, Func<Fin<T>> made) => Try.lift(made).Run().MapFail(_ => Fault.Of(EditingReason.Range, given));

    private static Fin<T> Typed(object made) => made is T held ? held : Fault.Of(EditingReason.Unfit, made);

    // --- [VALUES]

    public Option<Scale> Measure => this is Measured { Scale: var scale } ? Some(scale) : None;
    public Scale EffectiveScale => Measure.IfNone(static () => new Scale(s_quantity));

    internal static string Displayed(T value, Notation notation, QuantityFormat format, Seq<double> numbers)
        => numbers.Head.Filter(number => numbers.Count is 1
                && !Numbered(Some(value), number).Exists(result => result.Exists(parsed => EqDefault<T>.Equals(value, parsed))))
            .Bind(_ => WrittenLiteral(notation, format.Culture, value)).IfNone(() => format.Write(notation, numbers));

    public string Written(QuantityFormat format, T value) => Worded(format, value).IfNone(() => string.Create(format.Culture, $"{value}"));

    public Option<string> Worded(QuantityFormat format, T value) {
        StateShape shape = StateShape.Of<T>();
        return (value is IDriven { Driver: var followed } ? followed.Bind(key => Drivers.Find(driver => driver.Key == key)).Map(static driver => driver.Name) : None)
            || Number(value).Map(number => Displayed(value, Measure.Map(static scale => scale.Notation).IfNone(s_quantity), format, [number]))
            || (shape is StateShape.Maybe ? None : shape.Named(value))
            || (shape, value) switch {
                (_, bool stated) => Messages.Of(typeof(Messages).Assembly).Write(format.Culture, stated ? "Value.Yes" : "Value.No"),
                (_, string text) => text,
                (_, Unicolour color) => color.Hex,
                (StateShape.Maybe { Inner: var inner }, _) => inner.Read(new Present(this, value, format)),
                (StateShape.Value { Notation.IsSome: true }, IFormattable measured) => format.Culture.Figure(measured),
                (StateShape.Value or StateShape.Choice, IFormattable text) => text.ToString(format: null, format.Culture),
                (StateShape.Value { Key.IsSome: true }, _) => string.Create(format.Culture, $"{value}"),
                (StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping, _) => Option<string>.None,
            };
    }

    public Fin<T> Admitted(T value) {
        (T at, Option<Error> refusal) = Nearest(value);
        return refusal.Match<Fin<T>>(Some: static error => error, None: () => at);
    }

    internal Fin<T> Clamped(T value) => Admitted(Nearest(value).At);

    [Description("The value where it is taken, or a refusal a person reads with the limits beside it. Whoever holds the translations of a refusal says its sentence")]
    public Fin<T> Admitted(T value, QuantityFormat format, Func<string, string>? said = null)
        => Admitted(value).MapFail(refusal => refusal.IsType<Fault<EditingReason>>() ? Refused(refusal, format)
            : Error.New(refusal.Code, (said ?? (static sentence => sentence))(refusal.Message) + Measure.Bind(scale => scale.Extent(format)).Map(static extent => $". {extent}").IfNone(""), refusal));

    internal Error Refused(Error refusal, QuantityFormat format)
        => refusal.Reasons<EditingReason>().Head.Map(reason =>
            Error.New(refusal.Code, (reason == EditingReason.Range ? Measure.Bind(scale => scale.Extent(format)) : None).Match(
                Some: extent => Messages.Of(typeof(Messages).Assembly).Write(format.Culture, "Refusal.Outside", ("extent", extent)),
                None: () => Messages.Of(typeof(Messages).Assembly).Write(format.Culture, $"Refusal.{reason.Name}")), refusal)).IfNone(refusal);

    public (T At, Option<Error> Refusal) Nearest(T value)
        => this switch {
            _ when value is IDriven { Driver.IsSome: true } => (value, None),
            Measured { Scale: var scale } when StateShape.Of<T>() is StateShape.Maybe { Inner: var inner } => inner.Read(new Stopped(scale, value)),
            Measured { Scale: var scale } => Number(value)
                .Map(number => (Number: number, Stop: scale.Nearest(number)))
                .Map(held => (held.Stop.At.Equals(held.Number) ? value : Numbered(Some(value), held.Stop.At).Bind(static made => made.ToOption()).IfNone(value), held.Stop.Refusal))
                .IfNone((value, Option<Error>.None)),
            Offered { Open: true } => (value, None),
            Offered { Items: var items } => (value, items.Exists(item => item.Equals(value) || (item is IDriven held && held.Same(value)))
                ? None : Some<Error>(Fault.Of(EditingReason.Missing, value))),
            Text { Rules.Length: var limit } when value is string text => limit.Filter(most => text.Length > most)
                .Map(most => (most >= 0 && text[..(most > 0 && char.IsSurrogatePair(text, most - 1) ? most - 1 : most)] is T clamped
                    ? clamped : value, Some<Error>(Fault.Of(EditingReason.Range, value))))
                .IfNone((value, Option<Error>.None)),
            Any or Text or File => (value, None),
        };

    internal Option<double> Times(double factor)
        => factor is > 0d and < double.PositiveInfinity && Crossed.IsSome
            ? Measure.Map(scale => scale.Notation.Raised(factor))
                .Filter(static times => times is > 0d and < double.PositiveInfinity and not 1d && double.IsFinite(1d / times))
            : None;

    [Description("The same limits, choices or rules for values made from these")]
    public Domain<TOther> Mapped<TOther>(Func<T, TOther> item) where TOther : notnull
        => this switch {
            Any => new Domain<TOther>.Any(),
            Measured { Scale: var scale } => new Domain<TOther>.Measured(scale),
            Offered { Items: var items, Open: var open } => new Domain<TOther>.Offered(items.Map(item).Strict()) { Open = open },
            Text { Rules: var rules } => new Domain<TOther>.Text(rules),
            File { Rules: var rules } => new Domain<TOther>.File(rules),
        };

    internal Domain<T> Rescaled(double times) => Measure.Map<Domain<T>>(scale => new Measured(scale.Rescaled(times)) { Drivers = Drivers }).IfNone(this);

    internal static Fin<T> Multiplied(T value, double times)
        => times is 1d ? value
            : value is IDriven driven ? driven.Multiplied(times).Bind(Typed)
            : Crossed.ToFin(Fault.Of(EditingReason.Unfit, value)).Bind(crossing => crossing.Written(Some(value), crossing.Read(value) * times));

    public Seq<(Detent Mark, T Value)> Marked(Option<T> current)
        => Measure.Map(scale => scale.Detents.Choose(mark => Numbered(current, mark.At).Bind(static made => made.ToOption()).Map(value => (mark, value)))).IfNone([]);

    public Option<Detent> DetentAt(T value) => Measure.Bind(scale => Number(value).Bind(scale.DetentAt));

    internal Option<Fin<T>> Nudged(T value, int steps, StepSize size)
        => Measure.Bind(scale => Number(value).Bind(number => Numbered(Some(value), scale.Nudged(number, steps, size))));

    public Seq<T> Spread(Option<T> current, int count, bool centered = false) {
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

internal sealed record Crossing<T>(Func<T, double> Read, Func<Option<T>, double, Fin<T>> Written) where T : notnull {
    internal Option<(Func<Notation.Number, CultureInfo, string, Option<Fin<T>>> Parse, Func<Notation.Number, CultureInfo, T, string> Format)> Literal { get; init; }
}

public abstract record DomainRule<TState> where TState : notnull {
    internal Key Key { get; }

    private protected DomainRule(Key key) => Key = key;
}

internal sealed record DomainRule<TState, T>(Key Key, Func<TState, Domain<T>> Domain) : DomainRule<TState>(Key) where TState : notnull where T : notnull;

file sealed record Held<TState>(Property<TState> Property, TState State) : IShapeReader<Seq<Error>> where TState : notnull {
    public Seq<Error> Read<T>() where T : notnull
        => Property is Property<TState, T> typed
            ? typed.Read(State).Map(value => Domain.Refusals(typed.Domain(State), value)).IfNone([])
                .Map<Error>(refusal => Fault.Of(EditingReason.Range, Property.Key, inner: refusal))
            : [];
}

file sealed record Within<TOuter>(TOuter Outer, Option<Scale> Measure) : IShapeReader<Seq<Error>> where TOuter : notnull {
    public Seq<Error> Read<TInner>() where TInner : notnull
        => (Outer is Option<TInner> held ? held.ToSeq() : StateShape.Collection<TOuter, TInner>().Map(list => list.Items(Outer)).IfNone([]))
            .Bind(inner => Domain.Refusals(Measure.Map<Domain<TInner>>(static scale => new Domain<TInner>.Measured(scale)).IfNone(static () => new Domain<TInner>.Any()), inner));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Domain {
    public static Option<double> Number<T>(T value) where T : notnull => Domain<T>.Number(value);

    public static Option<Fin<T>> Numbered<T>(Option<T> current, double number) where T : notnull => Domain<T>.Numbered(current, number);

    [Description("A value as numbers and back, or none for a kind without them")]
    public static Option<Numbers<T>> Numbers<T>() where T : notnull => Properties.Numbers<T>.Derived;

    // --- [STATES]

    [Description("The state itself, or a fault for each of its numbers and texts outside the limits its members state, parts and list entries included")]
    public static Fin<TState> Admitted<TState>(TState state) where TState : notnull
        => Refusals(state) switch {
            { IsEmpty: true } => state,
            var refusals => Error.Many(refusals),
        };

    private static Seq<Error> Refusals<TState>(TState state) where TState : notnull
        => Property.Derived(state).Bind(property => property.Open(new Held<TState>(property, state))).Strict();

    internal static Seq<Error> Refusals<T>(Domain<T> domain, T value) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Maybe { Inner: var inner } => inner.Read(new Within<T>(value, domain.Measure)),
            StateShape.Sequence { Element: var element } => element.Read(new Within<T>(value, domain.Measure)),
            StateShape.Record or StateShape.Cases => Refusals(value),
            StateShape.Value or StateShape.Choice or StateShape.Mapping => (domain is Domain<T>.Measured or Domain<T>.Text ? domain.Nearest(value).Refusal
                : Domain<T>.Number(value).Filter(double.IsNaN).Map<Error>(number => Fault.Of(EditingReason.Range, number))).ToSeq(),
        };
}

public static class DomainRule {
    public static DomainRule<TState> Of<TState, T>(Key key, Func<TState, Domain<T>> domain) where TState : notnull where T : notnull
        => new DomainRule<TState, T>(key, domain);

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Domain<T>> domain) where TState : notnull where T : notnull
        => Of(Property.Keyed(member), domain);

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Scale> scale) where TState : notnull where T : notnull
        => Of(member, state => new Domain<T>.Measured(scale(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => Of(member, state => new Domain<T>.Offered(offered(state)) { Open = StateShape.Of<T>().Naming.IsSome });

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, Option<T>>> member, Func<TState, Seq<T>> offered) where TState : notnull where T : notnull
        => Of(member, state => new Domain<Option<T>>.Offered([None, .. offered(state).Map(Some)]) { Open = StateShape.Of<T>().Naming.IsSome });

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, TextRules> text) where TState : notnull where T : notnull
        => Of(member, state => new Domain<T>.Text(text(state)));

    public static DomainRule<TState> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, FileRules> file) where TState : notnull where T : notnull
        => Of(member, state => new Domain<T>.File(file(state)));

    public static Seq<DomainRule<TState>> Each<TState, TMember, T>(Expression<Func<TState, TMember>> member,
        Func<TState, Scale> scale, params Seq<Expression<Func<TMember, T>>> channels)
        where TState : notnull where T : notnull {
        Key outer = Property.Keyed(member);
        return channels.Map(channel => Of<TState, T>(Property.Keyed([outer, Property.Keyed(channel)]), state => new Domain<T>.Measured(scale(state))));
    }
}
