using System.Collections;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.IO.Hashing;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using LinqToDB.Expressions;
using LinqToDB.Internal.Expressions;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union FilterValue(bool, long, double, decimal, string, Guid, Instant, LocalDate, NodaTime.Duration, FilterValue.Binary, FilterValue.Choice) {
    public sealed record Binary(ImmutableArray<byte> Value) {
        public bool Equals([NotNullWhen(true)] Binary? other)
            => other is not null && Value.AsSpan().SequenceEqual(other.Value.AsSpan());

        public override int GetHashCode() => HashCode.Combine(XxHash3.HashToUInt64(Value.AsSpan()));
    }

    public sealed record Choice(string Name, decimal Ordinal);

    private static readonly MethodInfo s_key = StoreCodec.Family(Key<object>);
    private static readonly ConditionalWeakTable<Type, Func<object, FilterValue>> s_keys = [];

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Value}");

    internal object Scalar(Type type)
        => this switch {
            bool flag when type == typeof(bool) => flag,
            long number when !type.IsEnum && Type.GetTypeCode(type) is >= TypeCode.SByte and <= TypeCode.Int64
                => Convert.ChangeType(number, type, CultureInfo.InvariantCulture),
            double number when type == typeof(double) && double.IsFinite(number) => number,
            double number when type == typeof(float) && float.IsFinite((float)number) => (float)number,
            decimal number when type == typeof(decimal) => number,
            decimal number when type == typeof(ulong) && decimal.Truncate(number) == number => checked((ulong)number),
            string text when type == typeof(string) => text,
            string { Length: 1 } text when type == typeof(char) => text[0],
            Guid id when type == typeof(Guid) => id,
            Instant instant when type == typeof(Instant) => instant,
            LocalDate date when type == typeof(LocalDate) => date,
            Binary { Value: var bytes } when type == typeof(ImmutableArray<byte>) => bytes.IsDefault ? [] : bytes,
            Binary { Value: var bytes } when type == typeof(ReadOnlyMemory<byte>) => bytes.AsMemory(),
            Binary { Value: var bytes } when type == typeof(byte[]) => bytes.AsSpan().ToArray(),
            Choice { Name: var name, Ordinal: var ordinal } when type.IsEnum && Enum.TryParse(type, name, out object? item)
                && Convert.ToDecimal(item, CultureInfo.InvariantCulture) == ordinal => item,
            NodaTime.Duration span when type == typeof(NodaTime.Duration) => span,
            bool or long or double or decimal or string or Guid or Instant or LocalDate or NodaTime.Duration or Binary or Choice or null
                => throw new InvalidCastException($"{ToString()} cannot be represented by {type}"),
        };

    internal static FilterValue Parse(Type type, string text)
        => type switch {
            _ when type.IsEnum && Enum.TryParse(type, text, ignoreCase: true, out object? item) && Enum.IsDefined(type, item) => Of(item),
            _ when type == typeof(Instant) => InstantPattern.ExtendedIso.Parse(text).Value,
            _ when type == typeof(LocalDate) => LocalDatePattern.Iso.Parse(text).Value,
            _ when type == typeof(NodaTime.Duration) => DurationPattern.Roundtrip.Parse(text).Value,
            _ when type == typeof(Guid) && Guid.TryParse(text, CultureInfo.InvariantCulture, out Guid id) => id,
            _ when type == typeof(byte[]) || type == typeof(ImmutableArray<byte>) || type == typeof(ReadOnlyMemory<byte>)
                => Of(Convert.FromHexString(text.StartsWith("0x", StringComparison.OrdinalIgnoreCase) ? text.AsSpan(2) : text)),
            _ when type == typeof(float) && float.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out float single) => Of(single),
            _ when type == typeof(double) && double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double real) => real,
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

    internal static FilterValue Of(object value)
        => value switch {
            bool flag => flag,
            sbyte or byte or short or ushort or int or uint or long => Convert.ToInt64(value, CultureInfo.InvariantCulture),
            float or double => Convert.ToDouble(value, CultureInfo.InvariantCulture),
            decimal or ulong => Convert.ToDecimal(value, CultureInfo.InvariantCulture),
            string text => text,
            char letter => new string(letter, 1),
            Guid id => id,
            Instant instant => instant,
            LocalDate date => date,
            ImmutableArray<byte> bytes => new Binary(bytes),
            ReadOnlyMemory<byte> bytes => new Binary([.. bytes.Span]),
            byte[] bytes => new Binary([.. bytes]),
            Enum choice => new Choice(choice.ToString(), Convert.ToDecimal(choice, CultureInfo.InvariantCulture)),
            NodaTime.Duration span => span,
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
    internal sealed record All(Seq<Filter<T>> Terms) : Filter<T>;

    internal sealed record Any(Seq<Filter<T>> Terms) : Filter<T>;

    internal sealed record Not(Filter<T> Term) : Filter<T>;

    internal sealed record Compare(ColumnRef<T> Column, CompareOp Op, FilterValue Value) : Filter<T>;

    internal sealed record In(ColumnRef<T> Column, Seq<FilterValue> Values) : Filter<T>;

    internal sealed record IsNull(ColumnRef<T> Column) : Filter<T>;

    public static Filter<T> operator &(Filter<T> left, Filter<T> right) => left is All { Terms: var terms } ? new All(terms.Add(right)) : new All([left, right]);

    public static Filter<T> operator |(Filter<T> left, Filter<T> right) => left is Any { Terms: var terms } ? new Any(terms.Add(right)) : new Any([left, right]);

    public static Filter<T> operator !(Filter<T> term) => new Not(term);

    internal TResult Fold<TResult>(Func<Seq<TResult>, TResult> all, Func<Seq<TResult>, TResult> any, Func<TResult, TResult> not, Func<Compare, TResult> compare,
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

    public static Filter<T> Of<T>(Expression<Func<T, bool>> test) where T : class {
        ParameterExpression row = test.Parameters[0];
        return Lowered(test.Body);

        Filter<T> Lowered(Expression body)
            => body switch {
                _ when body.Find(row) is null => Value(body) is true ? new Filter<T>.All([]) : new Filter<T>.Any([]),
                BinaryExpression { NodeType: ExpressionType.AndAlso or ExpressionType.And, Left: var left, Right: var right } => Lowered(left) & Lowered(right),
                BinaryExpression { NodeType: ExpressionType.OrElse or ExpressionType.Or, Left: var left, Right: var right } => Lowered(left) | Lowered(right),
                UnaryExpression { NodeType: ExpressionType.Not, Operand: var operand } => !Lowered(operand),
                BinaryExpression { NodeType: ExpressionType.Equal } equal => Compared(equal.Left, equal.Right, CompareOp.Eq, CompareOp.Eq),
                BinaryExpression { NodeType: ExpressionType.NotEqual } unequal => !Compared(unequal.Left, unequal.Right, CompareOp.Eq, CompareOp.Eq),
                BinaryExpression { NodeType: ExpressionType.LessThan } less => Compared(less.Left, less.Right, CompareOp.Lt, CompareOp.Gt),
                BinaryExpression { NodeType: ExpressionType.LessThanOrEqual } most => Compared(most.Left, most.Right, CompareOp.Le, CompareOp.Ge),
                BinaryExpression { NodeType: ExpressionType.GreaterThan } greater => Compared(greater.Left, greater.Right, CompareOp.Gt, CompareOp.Lt),
                BinaryExpression { NodeType: ExpressionType.GreaterThanOrEqual } least => Compared(least.Left, least.Right, CompareOp.Ge, CompareOp.Le),
                MethodCallExpression { Method: var method, Object: var target, Arguments: var arguments } => Called(method, target is null ? [.. arguments] : [target, .. arguments]),
                MemberExpression { Member.Name: nameof(Option<>.IsNone), Expression: { } source } when OptionalColumn(source) is { } column => new Filter<T>.IsNull(column),
                MemberExpression { Member.Name: nameof(Option<>.IsSome) or nameof(Nullable<>.HasValue), Expression: { } source } when OptionalColumn(source) is { } column
                    => !new Filter<T>.IsNull(column),
                _ when ColumnRef.Read<T>(body, row) is { } column => new Filter<T>.Compare(column, CompareOp.Eq, Value: true),
                _ => throw Unsupported(body),
            };

        ColumnRef<T>? OptionalColumn(Expression source) => StoreSchema.Underlying(source.Type) == source.Type ? null : ColumnRef.Read<T>(source, row);

        Filter<T> Compared(Expression left, Expression right, CompareOp op, CompareOp mirrored)
            => (left, right) switch {
                (MethodCallExpression { Arguments: [var first, var second] } order, _) when order.Method == ColumnRef.s_ordinal && Value(right) is 0
                    => Compared(first, second, op, mirrored),
                (_, MethodCallExpression { Arguments: [var first, var second] } order) when order.Method == ColumnRef.s_ordinal && Value(left) is 0
                    => Compared(first, second, mirrored, op),
                _ when ColumnRef.Read<T>(left, row) is { } column => Related(column, op, right),
                _ when ColumnRef.Read<T>(right, row) is { } column => Related(column, mirrored, left),
                _ => throw Unsupported(left),
            };

        Filter<T> Called(MethodInfo method, Expression[] operands)
            => operands switch {
                [var source, var part, .. var rest] when method.DeclaringType == typeof(string) && Textual(method.Name) is { } op
                    && ColumnRef.Read<T>(source, row) is { } column && rest.All(other => Value(other) is StringComparison.Ordinal) => Related(column, op, part),
                [var items, var item, .. var rest] when method.Name is nameof(Enumerable.Contains)
                    && ColumnRef.Read<T>(item, row) is { } column && rest.All(other => Value(other) is null) => Among(column, items),
                [var first, ..] => throw Unsupported(first),
                [] => throw Unsupported(test),
            };

        Filter<T> Related(ColumnRef<T> column, CompareOp op, Expression value)
            => column.Lowered(Value(value)).Match<Filter<T>>(
                Some: held => new Filter<T>.Compare(column, op, held),
                None: () => op is CompareOp.Eq ? new Filter<T>.IsNull(column) : new Filter<T>.Any([]));

        Filter<T> Among(ColumnRef<T> column, Expression items) {
            Expression held = items switch {
                MethodCallExpression { Type.IsByRefLike: true, Arguments: [var array] } => array,
                UnaryExpression { Type.IsByRefLike: true, Operand: var array } => array,
                _ => items,
            };
            Seq<Option<FilterValue>> values = Value(held) is IEnumerable sequence ? toSeq(sequence.Cast<object?>()).Map(column.Lowered).Strict() : throw Unsupported(items);
            Filter<T> present = new Filter<T>.In(column, values.Somes());
            return values.ForAll(static value => value.IsSome) ? present : present | new Filter<T>.IsNull(column);
        }

        object? Value(Expression value) => value.Find(row) is null ? value.EvaluateExpression() : throw Unsupported(value);

        static CompareOp? Textual(string name)
            => name switch {
                nameof(string.Contains) => CompareOp.Contains,
                nameof(string.StartsWith) => CompareOp.StartsWith,
                nameof(string.EndsWith) => CompareOp.EndsWith,
                _ => null,
            };

        static ArgumentException Unsupported(Expression test) => new($"{test} sets no column of {typeof(T)} against a value", nameof(test));
    }

    public static Filter<T> IsNull<T>(ColumnRef<T> column) where T : class => new Filter<T>.IsNull(column);
}
