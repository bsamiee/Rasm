using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.IO.Hashing;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FilterValue {
    public sealed record Flag(bool Value) : FilterValue;

    public sealed record Integer(long Value) : FilterValue;

    public sealed record Real(double Value) : FilterValue;

    public sealed record Exact(decimal Value) : FilterValue;

    public sealed record Text(string Value) : FilterValue;

    public sealed record Uuid(Guid Value) : FilterValue;

    public sealed record Timestamp(Instant Value) : FilterValue;

    public sealed record CalendarDate(LocalDate Value) : FilterValue;

    public sealed record Binary(ImmutableArray<byte> Value) : FilterValue {
        public bool Equals([NotNullWhen(true)] Binary? other)
            => other is not null && Value.AsSpan().SequenceEqual(other.Value.AsSpan());

        public override int GetHashCode() => HashCode.Combine(XxHash3.HashToUInt64(Value.AsSpan()));
    }

    public sealed record Choice(string Name, decimal Ordinal) : FilterValue;

    public sealed record Span(NodaTime.Duration Value) : FilterValue;

    private static readonly MethodInfo s_key = StoreCodec.Family(Key<object>);
    private static readonly ConditionalWeakTable<Type, Func<object, FilterValue>> s_keys = [];

    internal object Scalar(Type type)
        => this switch {
            Flag flag when type == typeof(bool) => flag.Value,
            Integer number when !type.IsEnum && Type.GetTypeCode(type) is >= TypeCode.SByte and <= TypeCode.Int64
                => Convert.ChangeType(number.Value, type, CultureInfo.InvariantCulture),
            Real number when type == typeof(double) && double.IsFinite(number.Value) => number.Value,
            Real number when type == typeof(float) && float.IsFinite((float)number.Value) => (float)number.Value,
            Exact number when type == typeof(decimal) => number.Value,
            Exact number when type == typeof(ulong) && decimal.Truncate(number.Value) == number.Value => checked((ulong)number.Value),
            Text text when type == typeof(string) => text.Value,
            Text { Value: [var letter] } when type == typeof(char) => letter,
            Uuid id when type == typeof(Guid) => id.Value,
            Timestamp instant when type == typeof(Instant) => instant.Value,
            CalendarDate date when type == typeof(LocalDate) => date.Value,
            Binary binary when type == typeof(ImmutableArray<byte>) => binary.Value.IsDefault ? [] : binary.Value,
            Binary binary when type == typeof(ReadOnlyMemory<byte>) => binary.Value.AsMemory(),
            Binary binary when type == typeof(byte[]) => binary.Value.AsSpan().ToArray(),
            Choice choice when type.IsEnum && Enum.TryParse(type, choice.Name, out object? item)
                && Convert.ToDecimal(item, CultureInfo.InvariantCulture) == choice.Ordinal => item,
            Span span when type == typeof(NodaTime.Duration) => span.Value,
            Flag or Integer or Real or Exact or Text or Uuid or Timestamp or CalendarDate or Binary or Choice or Span
                => throw new InvalidCastException($"{this} cannot be represented by {type}"),
        };

    internal static FilterValue Parse(Type type, string text)
        => type switch {
            _ when type.IsEnum && Enum.TryParse(type, text, ignoreCase: true, out object? item) && Enum.IsDefined(type, item) => Of(item),
            _ when type == typeof(Instant) => new Timestamp(InstantPattern.ExtendedIso.Parse(text).Value),
            _ when type == typeof(LocalDate) => new CalendarDate(LocalDatePattern.Iso.Parse(text).Value),
            _ when type == typeof(NodaTime.Duration) => new Span(DurationPattern.Roundtrip.Parse(text).Value),
            _ when type == typeof(Guid) && Guid.TryParse(text, CultureInfo.InvariantCulture, out Guid id) => new Uuid(id),
            _ when type == typeof(byte[]) || type == typeof(ImmutableArray<byte>) || type == typeof(ReadOnlyMemory<byte>)
                => new Binary(ImmutableCollectionsMarshal.AsImmutableArray(Convert.FromHexString(text.StartsWith("0x", StringComparison.OrdinalIgnoreCase) ? text.AsSpan(2) : text))),
            _ when type == typeof(float) && float.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out float single) => new Real(single),
            _ when type == typeof(double) && double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double real) => new Real(real),
            _ when !type.IsEnum && Type.GetTypeCode(type) is TypeCode.String or TypeCode.Decimal or (>= TypeCode.Boolean and <= TypeCode.UInt64)
                => Of(Convert.ChangeType(text, type, CultureInfo.InvariantCulture)),
            _ => throw new FormatException($"{text} is not a {type}"),
        };

    internal static Option<FilterValue> Optioned(object? value)
        => value switch {
            null => None,
            IOptional optional => optional.MatchUntyped(Optioned, static () => Option<FilterValue>.None),
            _ => Of(value),
        };

    private static FilterValue Of(object value)
        => value switch {
            bool flag => new Flag(flag),
            sbyte or byte or short or ushort or int or uint or long => new Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture)),
            float or double => new Real(Convert.ToDouble(value, CultureInfo.InvariantCulture)),
            decimal or ulong => new Exact(Convert.ToDecimal(value, CultureInfo.InvariantCulture)),
            string text => new Text(text),
            char letter => new Text(new string(letter, 1)),
            Guid id => new Uuid(id),
            Instant instant => new Timestamp(instant),
            LocalDate date => new CalendarDate(date),
            ImmutableArray<byte> bytes => new Binary(bytes),
            ReadOnlyMemory<byte> bytes => new Binary([.. bytes.Span]),
            byte[] bytes => new Binary([.. bytes]),
            Enum choice => new Choice(choice.ToString(), Convert.ToDecimal(choice, CultureInfo.InvariantCulture)),
            NodaTime.Duration span => new Span(span),
            _ => s_keys.GetValue(value.GetType(), static type => StoreCodec.KeyedBy(type)
                    .Map(static arguments => StoreCodec.Closed<Func<object, FilterValue>>(s_key, [arguments[1]]))
                    .IfNone(() => throw new ArgumentException($"{type} lowers to no filter value", nameof(type))))(value),
        };

    private static FilterValue Key<TKey>(object value) where TKey : notnull
        => ((IConvertible<TKey>)value).ToValue() is { } key ? Of(key) : throw new ArgumentException($"{value.GetType()} has no key", nameof(value));
}

public enum CompareOp {
    Eq,
    Lt,
    Le,
    Gt,
    Ge,
    Contains,
    StartsWith,
    EndsWith,
}

public closed record Filter<T> where T : class {
    public sealed record All(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Any(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Not(Filter<T> Term) : Filter<T>;

    public sealed record Compare(ColumnRef<T> Column, CompareOp Op, FilterValue Value) : Filter<T>;

    public sealed record In(ColumnRef<T> Column, Seq<FilterValue> Values) : Filter<T>;

    public sealed record IsNull(ColumnRef<T> Column) : Filter<T>;

    public static Filter<T> operator &(Filter<T> left, Filter<T> right) => left is All { Terms: var terms } ? new All(terms.Add(right)) : new All([left, right]);

    public static Filter<T> operator |(Filter<T> left, Filter<T> right) => left is Any { Terms: var terms } ? new Any(terms.Add(right)) : new Any([left, right]);

    public static Filter<T> operator !(Filter<T> term) => new Not(term);

    public TResult Fold<TResult>(Func<Seq<TResult>, TResult> all, Func<Seq<TResult>, TResult> any, Func<TResult, TResult> not, Func<Compare, TResult> compare,
        Func<In, TResult> membership, Func<IsNull, TResult> isNull) {
        return Folded(this).Run();

        Trampoline<TResult> Folded(Filter<T> filter)
            => filter switch {
                All { Terms: var terms } => Folds(terms, []).Bind(results => Trampoline.More(() => Trampoline.Pure(all(results)))),
                Any { Terms: var terms } => Folds(terms, []).Bind(results => Trampoline.More(() => Trampoline.Pure(any(results)))),
                Not { Term: var term } => Trampoline.More(() => Folded(term)).Bind(result => Trampoline.More(() => Trampoline.Pure(not(result)))),
                Compare comparison => Trampoline.Pure(compare(comparison)),
                In members => Trampoline.Pure(membership(members)),
                IsNull absent => Trampoline.Pure(isNull(absent)),
            };

        Trampoline<Seq<TResult>> Folds(Seq<Filter<T>> terms, Seq<TResult> done)
            => terms.Head
                .Map(head => Trampoline.More(() => Folded(head)).Bind(result => Trampoline.More(() => Folds(terms.Tail, done.Add(result)))))
                .IfNone(() => Trampoline.Pure(done));
    }

    public Fin<TResult> Bind<TResult>(MappingSchema mapping,
        Func<Seq<Fin<TResult>>, Fin<TResult>> all,
        Func<Seq<Fin<TResult>>, Fin<TResult>> any,
        Func<Fin<TResult>, Fin<TResult>> not,
        Func<ColumnRef<T>, ColumnDescriptor, CompareOp, FilterValue, Fin<TResult>> compare,
        Func<ColumnRef<T>, ColumnDescriptor, Seq<FilterValue>, Fin<TResult>> membership,
        Func<ColumnRef<T>, ColumnDescriptor, Fin<TResult>> isNull) {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(T));
        return Fold(
            all,
            any,
            not,
            comparison => entity.Described(comparison.Column).Bind(column => !comparison.Column.Supports(comparison.Op)
                ? Fault.Of(StorageReason.Invalid, (Column: comparison.Column.MemberName, comparison.Op, comparison.Value))
                : comparison.Op.IsOrdered && comparison.Column.IsTextualExact(column, mapping)
                    ? Fault.Of(StorageReason.Unsupported, (Column: comparison.Column.MemberName, comparison.Op, comparison.Value))
                    : compare(comparison.Column, column, comparison.Op, comparison.Value)),
            members => entity.Described(members.Column).Bind(column => membership(members.Column, column, members.Values)),
            absent => entity.Described(absent.Column).Bind(column => isNull(absent.Column, column)));
    }

    public Fin<Expression<Func<T, bool>>> Predicate(MappingSchema mapping) {
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        return Bind(
                mapping,
                static bodies => Logical(bodies, Expression.AndAlso, identityValue: true),
                static bodies => Logical(bodies, Expression.OrElse, identityValue: false),
                static body => body.Map<Expression>(Expression.Not),
                (reference, column, op, value) => reference.Compared(row, column, op, value, mapping),
                (reference, _, values) => values.IsEmpty ? Expression.Constant(false) : reference.Membership(row, values, mapping),
                (reference, _) => StoreMapping.IsNull(reference.Access(row)))
            .Map(body => Expression.Lambda<Func<T, bool>>(body, row));

        static Fin<Expression> Logical(Seq<Fin<Expression>> operands, Func<Expression, Expression, Expression> combine, bool identityValue)
            => operands.Traverse(identity).As().Map(held => held.Head.Map(first => held.Tail.Fold(first, combine))
                .IfNone(() => Expression.Constant(identityValue)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Filter {
    extension(CompareOp op) {
        internal bool IsOrdered => op is CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge;

        internal bool IsTextual => op is CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith;
    }

    public static Filter<T> Compare<T, TValue>(Expression<Func<T, TValue>> member, TValue value, CompareOp op = CompareOp.Eq) where T : class
        => FilterValue.Optioned(value).Match<Filter<T>>(
            Some: held => new Filter<T>.Compare(ColumnRef.Of(member), op, held),
            None: () => op is CompareOp.Eq ? new Filter<T>.IsNull(ColumnRef.Of(member)) : new Filter<T>.Any([]));

    public static Filter<T> In<T, TValue>(Expression<Func<T, TValue>> member, Seq<TValue> values) where T : class
        => (values.Map(static value => FilterValue.Optioned(value)).Strict(), ColumnRef.Of(member)) switch {
            (var lowered, var column) when lowered.Exists(static held => held.IsNone) => lowered.Somes() switch {
                { IsEmpty: true } => new Filter<T>.IsNull(column),
                var present => new Filter<T>.In(column, present) | new Filter<T>.IsNull(column),
            },
            (var lowered, var column) => new Filter<T>.In(column, lowered.Somes()),
        };

    public static Filter<T> IsNull<T, TValue>(Expression<Func<T, TValue>> member) where T : class => IsNull(ColumnRef.Of(member));

    public static Filter<T> IsNull<T>(ColumnRef<T> column) where T : class => new Filter<T>.IsNull(column);
}
