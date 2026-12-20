using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.IO.Hashing;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FilterValue {
    private static readonly MethodInfo s_key = StoreCodec.Family(Key<object>);
    private static readonly ConditionalWeakTable<Type, Func<object, FilterValue>> s_keys = [];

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
            => other is not null && (Value.IsDefault ? [] : Value.AsSpan()).SequenceEqual(other.Value.IsDefault ? [] : other.Value.AsSpan());

        public override int GetHashCode() => HashCode.Combine(XxHash3.HashToUInt64(Value.IsDefault ? [] : Value.AsSpan()));
    }

    public sealed record Choice(string Name, decimal Ordinal) : FilterValue;

    public sealed record Span(NodaTime.Duration Value) : FilterValue;

    internal object Clr
        => this switch {
            Flag { Value: var flag } => flag,
            Integer { Value: var integer } => integer,
            Real { Value: var real } => real,
            Exact { Value: var exact } => exact,
            Text { Value: var text } => text,
            Uuid { Value: var id } => id,
            Timestamp { Value: var instant } => instant,
            CalendarDate { Value: var date } => date,
            Binary { Value: var bytes } => ImmutableCollectionsMarshal.AsArray(bytes) ?? [],
            Choice { Name: var name } => name,
            Span { Value: var span } => span,
        };

    internal bool Supports(CompareOp op)
        => op is CompareOp.Eq || this switch {
            Text => true,
            Integer or Real or Exact or Timestamp or CalendarDate or Span => op.IsOrdered,
            Flag or Uuid or Binary or Choice => false,
        };

    internal static Option<FilterValue> Optioned(object value)
        => value is IOptional optional ? optional.MatchUntyped(static inner => Optional(inner).Bind(Optioned), static () => Option<FilterValue>.None) : Of(value);

    internal static Fin<Option<FilterValue>> TryOptioned(object? value)
        => value is null
            ? Option<FilterValue>.None
            : Try.lift(() => Optioned(value)).Run().MapFail(error => Fault.Of(StorageReason.Invalid, value.GetType(), inner: error));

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
                    .ValueUnsafe()
                ?? throw new ArgumentException($"{type} lowers to no filter value", nameof(type)))(value),
        };

    private static FilterValue Key<TKey>(object value) where TKey : notnull
        => ((IConvertible<TKey>)value).ToValue() is { } key ? Of(key) : throw new ArgumentException($"{value.GetType()} has no key", nameof(value));
}

public sealed record ColumnRef<T> where T : class {
    private static readonly FrozenDictionary<string, ColumnRef<T>> s_columns = ColumnRef.Properties(typeof(T))
        .GroupBy(static member => member.Name, StringComparer.Ordinal)
        .Select(static members => members.Take(2).ToArray())
        .Where(static members => members is [{ GetMethod: { } getter }]
            && (getter.GetBaseDefinition() != getter
                || getter.DeclaringType?.BaseType?.GetMember(members[0].Name, MemberTypes.Property, BindingFlags.Instance | BindingFlags.Public) is null or []))
        .ToFrozenDictionary(static members => members[0].Name, static members => new ColumnRef<T>(members[0]), StringComparer.Ordinal);

    private readonly Lazy<Func<T, object?>> _read;

    private ColumnRef(PropertyInfo member) {
        Member = member;
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        Selector = Expression.Lambda<Func<T, object?>>(Expression.Convert(Access(row), typeof(object)), row);
        Unwrapped = StoreSchema.Underlying(member.PropertyType);
        Leaf = StoreCodec.KeyedBy(Unwrapped).Map(static arguments => arguments[1]).IfNone(Unwrapped);
        _read = new(Selector.Compile);
    }

    internal PropertyInfo Member { get; }

    internal Type Unwrapped { get; }

    internal Type Leaf { get; }

    public string MemberName => Member.Name;

    public Expression<Func<T, object?>> Selector { get; }

    internal MemberExpression Access(ParameterExpression row) => Expression.MakeMemberAccess(row, Member);

    internal bool IsNullable(ColumnDescriptor column) => Member.PropertyType != Unwrapped || (!Member.PropertyType.IsValueType && column.CanBeNull);

    internal Fin<Option<FilterValue>> ReadValue(T row) => FilterValue.TryOptioned(_read.Value(row));

    internal static Fin<ColumnRef<T>> Named(string memberName)
        => memberName is not null && s_columns.TryGetValue(memberName, out ColumnRef<T>? column)
            ? column
            : Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: memberName));

    internal static Fin<ColumnRef<T>> SearchNamed(string memberName) {
        if (memberName is null)
            return Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: memberName));
        if (s_columns.TryGetValue(memberName, out ColumnRef<T>? exact))
            return exact;
        Seq<ColumnRef<T>> matches = toSeq(s_columns.Values)
            .Filter(column => StringComparer.OrdinalIgnoreCase.Equals(column.MemberName, memberName))
            .Strict();
        return matches.Count is 1
            ? matches[0]
            : Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: memberName));
    }

    internal static ColumnRef<T> Of(PropertyInfo property)
        => s_columns.TryGetValue(property.Name, out ColumnRef<T>? column) && column.Member.HasSameMetadataDefinitionAs(property)
            ? column
            : throw new ArgumentException($"{property} is not an unambiguous readable column of {typeof(T)}", nameof(property));

    internal bool Exact(FilterValue value)
        => value is FilterValue.Exact || Leaf == typeof(decimal) || Leaf == typeof(ulong) || (Leaf.IsEnum && Leaf.GetEnumUnderlyingType() == typeof(ulong));

    internal bool IsTextualExact(ColumnDescriptor column, MappingSchema mapping, Option<FilterValue> value = default) {
        bool isExact = value.Match(Some: Exact, None: () => Leaf == typeof(decimal) || Leaf == typeof(ulong) || (Leaf.IsEnum && Leaf.GetEnumUnderlyingType() == typeof(ulong)));
        if (!isExact)
            return false;

        DataType storage = column.GetDbDataType(completeDataType: true).DataType switch {
            DataType.Undefined => mapping.GetDataType(Leaf).Type.DataType,
            var resolved => resolved,
        };
        return column.IsText || storage is DataType.NVarChar or DataType.VarChar or DataType.Text or DataType.NChar or DataType.Char;
    }

    internal bool MatchesKind(FilterValue value)
        => value switch {
            FilterValue.Flag => Leaf == typeof(bool),
            FilterValue.Integer => Leaf == typeof(sbyte) || Leaf == typeof(byte) || Leaf == typeof(short) || Leaf == typeof(ushort)
                || Leaf == typeof(int) || Leaf == typeof(uint) || Leaf == typeof(long),
            FilterValue.Real { Value: var real } => Leaf == typeof(float)
                ? double.IsFinite(real) && float.IsFinite((float)real)
                : Leaf == typeof(double) && double.IsFinite(real),
            FilterValue.Exact { Value: var exact } => Leaf == typeof(decimal)
                || (Leaf == typeof(ulong) && exact is >= 0m and <= ulong.MaxValue && decimal.Truncate(exact) == exact),
            FilterValue.Text { Value: var text } => Leaf == typeof(string) || (Leaf == typeof(char) && text.Length is 1),
            FilterValue.Uuid => Leaf == typeof(Guid),
            FilterValue.Timestamp => Leaf == typeof(Instant),
            FilterValue.CalendarDate => Leaf == typeof(LocalDate),
            FilterValue.Binary => Leaf == typeof(byte[]) || Leaf == typeof(ImmutableArray<byte>) || Leaf == typeof(ReadOnlyMemory<byte>),
            FilterValue.Choice => Leaf.IsEnum,
            FilterValue.Span => Leaf == typeof(NodaTime.Duration),
        };

    internal Fin<FilterValue> ParseValue(string text) {
        return ParsedLeaf(text).Bind(value => Unwrapped == Leaf ? value : ValidatedKey(value).Map(_ => value));

        Fin<Unit> ValidatedKey(FilterValue value)
            => Try.lift(() => value.Clr.GetType() == Leaf
                    ? value.Clr
                    : value switch {
                        FilterValue.Choice { Name: var name } when Leaf.IsEnum => Enum.Parse(Leaf, name),
                        FilterValue.Binary { Value: var bytes } when Leaf == typeof(ImmutableArray<byte>) => bytes.IsDefault ? [] : bytes,
                        FilterValue.Binary { Value: var bytes } when Leaf == typeof(ReadOnlyMemory<byte>)
                            => new ReadOnlyMemory<byte>(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
                        FilterValue.Flag or FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text or FilterValue.Uuid
                            or FilterValue.Timestamp or FilterValue.CalendarDate or FilterValue.Binary or FilterValue.Choice or FilterValue.Span
                            => Convert.ChangeType(value.Clr, Leaf, CultureInfo.InvariantCulture),
                    })
                .Run()
                .MapFail(error => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: value), inner: error))
                .Bind(key => key is null ? Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: value)) : ColumnRef.ValidateKey(Unwrapped, key));
    }

    private Fin<FilterValue> ParsedLeaf(string text) {
        Fault<StorageReason> invalid = Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: text));
        if (Leaf == typeof(string))
            return new FilterValue.Text(text);
        if (Leaf == typeof(char))
            return text.Length is 1 ? new FilterValue.Text(text) : invalid;
        if (Leaf == typeof(bool))
            return bool.TryParse(text, out bool flag) ? new FilterValue.Flag(flag) : invalid;
        if (Leaf == typeof(sbyte))
            return sbyte.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out sbyte value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(byte))
            return byte.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out byte value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(short))
            return short.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out short value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(ushort))
            return ushort.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out ushort value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(int))
            return int.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out int value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(uint))
            return uint.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(long))
            return long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out long value) ? new FilterValue.Integer(value) : invalid;
        if (Leaf == typeof(ulong))
            return ulong.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong value) ? new FilterValue.Exact(value) : invalid;
        if (Leaf == typeof(decimal))
            return decimal.TryParse(text, NumberStyles.Number, CultureInfo.InvariantCulture, out decimal value) ? new FilterValue.Exact(value) : invalid;
        if (Leaf == typeof(float))
            return float.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out float value) && float.IsFinite(value) ? new FilterValue.Real(value) : invalid;
        if (Leaf == typeof(double))
            return double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) && double.IsFinite(value) ? new FilterValue.Real(value) : invalid;
        if (Leaf == typeof(Guid))
            return Guid.TryParse(text, CultureInfo.InvariantCulture, out Guid id) ? new FilterValue.Uuid(id) : invalid;
        if (Leaf == typeof(Instant)) {
            ParseResult<Instant> parsed = InstantPattern.ExtendedIso.Parse(text);
            return parsed.Success ? new FilterValue.Timestamp(parsed.Value) : invalid;
        }

        if (Leaf == typeof(LocalDate)) {
            ParseResult<LocalDate> parsed = LocalDatePattern.Iso.Parse(text);
            return parsed.Success ? new FilterValue.CalendarDate(parsed.Value) : invalid;
        }

        if (Leaf == typeof(NodaTime.Duration)) {
            ParseResult<NodaTime.Duration> parsed = DurationPattern.Roundtrip.Parse(text);
            return parsed.Success ? new FilterValue.Span(parsed.Value) : invalid;
        }

        if (Leaf.IsEnum)
            return Enum.TryParse(Leaf, text, ignoreCase: true, out object? parsed) && parsed is Enum choice && Enum.IsDefined(Leaf, choice)
                ? new FilterValue.Choice(choice.ToString(), Convert.ToDecimal(choice, CultureInfo.InvariantCulture))
                : invalid;
        if (Leaf == typeof(byte[]) || Leaf == typeof(ImmutableArray<byte>) || Leaf == typeof(ReadOnlyMemory<byte>)) {
            string hex = text.StartsWith("0x", StringComparison.OrdinalIgnoreCase) ? text[2..] : text;
            return Try.lift(FilterValue () => new FilterValue.Binary([.. Convert.FromHexString(hex)])).Run()
                .MapFail(error => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: text), inner: error));
        }

        return invalid;
    }

    internal Fin<Expression> Constant(Option<FilterValue> value, MappingSchema mapping)
        => mapping.GetEntityDescriptor(typeof(T)).Described(MemberName).Bind(column => Assigned(column, value, mapping));

    private Fin<Expression> Assigned(ColumnDescriptor column, Option<FilterValue> value, MappingSchema mapping)
        => value.Match(
            Some: held => Converted(held, mapping),
            None: () => Fault.Unless(
                    IsNullable(column),
                    StorageReason.Invalid,
                    (Column: MemberName, Value: value))
                .Map<Expression>(_ => Expression.Default(Member.PropertyType)));

    private Fin<Expression> Converted(FilterValue value, MappingSchema mapping)
        => Try.lift(Expression () => {
            object? scalar = value switch {
                FilterValue.Binary { Value: var bytes } when Unwrapped == typeof(ImmutableArray<byte>) => bytes.IsDefault ? [] : bytes,
                FilterValue.Binary { Value: var bytes } when Unwrapped == typeof(ReadOnlyMemory<byte>)
                    => new ReadOnlyMemory<byte>(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
                FilterValue.Choice { Name: var name } when Unwrapped.IsEnum && Unwrapped.GetEnumUnderlyingType() == typeof(ulong)
                    => Enum.Parse(Unwrapped, name),
                FilterValue.Binary or FilterValue.Flag or FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text
                    or FilterValue.Uuid or FilterValue.Timestamp or FilterValue.CalendarDate or FilterValue.Choice or FilterValue.Span
                    => mapping.ChangeType(value.Clr, Unwrapped),
            };
            return Member.PropertyType == Unwrapped
                ? Expression.Constant(scalar, Unwrapped)
                : Nullable.GetUnderlyingType(Member.PropertyType) is { } underlying
                    ? Expression.Convert(Expression.Constant(scalar, underlying), Member.PropertyType)
                    : Expression.Constant(mapping.ChangeType(scalar, Member.PropertyType), Member.PropertyType);
        })
            .Run()
            .MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Value: value), inner: error));

    internal Fin<Expression> Membership(ParameterExpression row, Seq<FilterValue> values, MappingSchema mapping)
        => from column in mapping.GetEntityDescriptor(typeof(T)).Described(MemberName)
           from constants in values.Traverse(value => Converted(value, mapping)).As()
           select (Expression)Expression.Call(
               ColumnRef.s_contains.MakeGenericMethod(Member.PropertyType),
               Expression.NewArrayInit(Member.PropertyType, constants.AsEnumerable()),
               Access(row));

    internal Fin<Expression> Compared(ParameterExpression row, CompareOp op, FilterValue value, MappingSchema mapping) {
        return mapping.GetEntityDescriptor(typeof(T)).Described(MemberName).Bind(Compare);

        Fin<Expression> Compare(ColumnDescriptor column)
            => !value.Supports(op) || (op.IsTextual && Member.PropertyType != typeof(string))
                ? Fault.Of(StorageReason.Invalid, (Column: MemberName, Op: op, Value: value))
                : IsTextualExact(column, mapping, Some(value)) && op.IsOrdered
                    ? Fault.Of(StorageReason.Unsupported, (Column: MemberName, Op: op, Value: value))
                    : Converted(value, mapping).Bind(Binary);

        Fin<Expression> Binary(Expression constant)
            => Try.lift(Expression () => op switch {
                CompareOp.Eq => Expression.Equal(Access(row), constant),
                CompareOp.Contains => Expression.Call(Access(row), ColumnRef.s_containsText, constant),
                CompareOp.StartsWith => Expression.Call(Access(row), ColumnRef.s_startsWith, constant),
                CompareOp.EndsWith => Expression.Call(Access(row), ColumnRef.s_endsWith, constant),
                CompareOp.Lt => Ordered(ExpressionType.LessThan, constant),
                CompareOp.Le => Ordered(ExpressionType.LessThanOrEqual, constant),
                CompareOp.Gt => Ordered(ExpressionType.GreaterThan, constant),
                CompareOp.Ge => Ordered(ExpressionType.GreaterThanOrEqual, constant),
            })
                .Run()
                .MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Op: op, Value: value), inner: error));

        Expression Ordered(ExpressionType kind, Expression constant)
            => Member.PropertyType == typeof(string)
                ? Expression.MakeBinary(kind, Expression.Call(ColumnRef.s_ordinal, Access(row), constant), Expression.Constant(0))
                : Expression.MakeBinary(kind, Access(row), constant);
    }

    internal Fin<Expression> SeekCompared(ParameterExpression row, CompareOp op, FilterValue value, MappingSchema mapping) {
        return mapping.GetEntityDescriptor(typeof(T)).Described(MemberName).Bind(Compare);

        Fin<Expression> Compare(ColumnDescriptor column)
            => op is not (CompareOp.Gt or CompareOp.Lt) || !MatchesKind(value)
                ? Fault.Of(StorageReason.Invalid, (Column: MemberName, Op: op, Value: value))
                : IsTextualExact(column, mapping, Some(value))
                    ? Fault.Of(StorageReason.Unsupported, (Column: MemberName, Op: op, Value: value))
                    : Converted(value, mapping).Bind(constant => Order(column, constant));

        Fin<Expression> Order(ColumnDescriptor column, Expression constant) {
            ExpressionType comparison = op is CompareOp.Gt ? ExpressionType.GreaterThan : ExpressionType.LessThan;
            MemberExpression access = Access(row);
            return Member.PropertyType == typeof(string)
                ? Expression.MakeBinary(comparison, Expression.Call(ColumnRef.s_ordinal, access, constant), Expression.Constant(0))
                : ColumnRef.SupportsBinaryOrder(Member.PropertyType)
                    ? Try.lift(Expression () => Expression.MakeBinary(comparison, access, constant)).Run()
                        .MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Op: op, Value: value), inner: error))
                    : ProviderConstant(column, constant).Map(bound => op is CompareOp.Gt
                        ? StoreMapping.GreaterThan(access, bound)
                        : StoreMapping.LessThan(access, bound));
        }

        Fin<Expression> ProviderConstant(ColumnDescriptor column, Expression constant) {
            if (column.ValueConverter is not { ToProviderExpression.ReturnType: var providerType })
                return constant;

            Type target = Nullable.GetUnderlyingType(providerType) ?? providerType;
            return Try.lift(Expression () => Expression.Constant(
                    value switch {
                        FilterValue.Choice { Ordinal: var ordinal } when target == typeof(ulong) => (ulong)ordinal,
                        FilterValue.Binary { Value: var bytes } when target == typeof(ImmutableArray<byte>) => bytes.IsDefault ? [] : bytes,
                        FilterValue.Binary { Value: var bytes } when target == typeof(ReadOnlyMemory<byte>)
                            => new ReadOnlyMemory<byte>(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
                        FilterValue.Binary or FilterValue.Flag or FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text
                            or FilterValue.Uuid or FilterValue.Timestamp or FilterValue.CalendarDate or FilterValue.Choice or FilterValue.Span
                            => mapping.ChangeType(value.Clr, target),
                    },
                    target))
                .Run()
                .MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Value: value), inner: error));
        }
    }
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

    public Fin<Expression<Func<T, bool>>> Predicate(MappingSchema mapping) {
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        return Fold(
                static bodies => bodies.Traverse(identity).As()
                    .Map(static held => held.Head.Map(first => held.Tail.Fold(first, Expression.AndAlso)).IfNone(static () => Expression.Constant(true))),
                static bodies => bodies.Traverse(identity).As()
                    .Map(static held => held.Head.Map(first => held.Tail.Fold(first, Expression.OrElse)).IfNone(static () => Expression.Constant(false))),
                static body => body.Map<Expression>(Expression.Not),
                comparison => comparison.Column.Compared(row, comparison.Op, comparison.Value, mapping),
                members => members.Values.IsEmpty ? Expression.Constant(false) : members.Column.Membership(row, members.Values, mapping),
                absent => mapping.GetEntityDescriptor(typeof(T)).Described(absent.Column.MemberName).Map(_ => StoreMapping.IsNull(absent.Column.Access(row))))
            .Map(body => Expression.Lambda<Func<T, bool>>(body, row));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColumnRef {
    internal static readonly MethodInfo s_contains = StoreCodec.Family((Func<IEnumerable<object>, object, bool>)Enumerable.Contains);
    internal static readonly MethodInfo s_ordinal = ((Func<string, string, int>)string.CompareOrdinal).Method;
    internal static readonly MethodInfo s_containsText = ((Func<string, bool>)"".Contains).Method;
    internal static readonly MethodInfo s_startsWith = ((Func<string, bool>)"".StartsWith).Method;
    internal static readonly MethodInfo s_endsWith = ((Func<string, bool>)"".EndsWith).Method;
    private static readonly MethodInfo s_validateKey = StoreCodec.Family(ValidateKey<StorageReason, string, ValidationError>);
    private static readonly ConditionalWeakTable<Type, Func<object, Fin<Unit>>> s_keyValidators = [];

    internal static Fin<Unit> ValidateKey(Type type, object key)
        => s_keyValidators.GetValue(type, static target => StoreCodec.KeyedBy(target)
            .Map(static arguments => StoreCodec.Closed<Func<object, Fin<Unit>>>(s_validateKey, arguments))
            .IfNone(static () => static _ => unit))(key);

    private static Fin<Unit> ValidateKey<TValue, TKey, TError>(object key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => TValue.Validate((TKey)key, provider: null, out TValue? _) is { } refusal
            ? Fault.Of(StorageReason.Invalid, (Type: typeof(TValue), Key: key, Refusal: refusal.ToString()))
            : unit;

    extension(CompareOp op) {
        internal bool IsOrdered => op is CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge;

        internal bool IsTextual => op is CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith;
    }

    internal static bool SupportsBinaryOrder(Type type) {
        Type bare = Nullable.GetUnderlyingType(type) ?? type;
        return bare == typeof(sbyte) || bare == typeof(byte) || bare == typeof(short) || bare == typeof(ushort)
            || bare == typeof(int) || bare == typeof(uint) || bare == typeof(long) || bare == typeof(ulong)
            || bare == typeof(float) || bare == typeof(double) || bare == typeof(decimal) || bare == typeof(char)
            || (bare.GetMethod("op_GreaterThan", BindingFlags.Public | BindingFlags.Static, [bare, bare]) is not null
                && bare.GetMethod("op_LessThan", BindingFlags.Public | BindingFlags.Static, [bare, bare]) is not null);
    }

    internal static Seq<PropertyInfo> Properties(Type row)
        => toSeq(row
            .GetProperties(BindingFlags.Instance | BindingFlags.Public)
            .Where(static member => member is { GetMethod.IsPublic: true, PropertyType: { IsByRefLike: false, IsByRef: false, IsPointer: false, IsFunctionPointer: false } }
                && member.GetIndexParameters() is []))
            .Strict();

    public static ColumnRef<T> Of<T, TValue>(Expression<Func<T, TValue>> member) where T : class
        => Stripped(member.Body) is MemberExpression { Member: PropertyInfo property, Expression: var source } && source == member.Parameters[0]
            ? ColumnRef<T>.Of(property)
            : throw new ArgumentException($"{member} reads no property of its parameter", nameof(member));

    private static Expression Stripped(Expression body)
        => body is UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } ? Stripped(operand) : body;
}

public static class Filter {
    public static Filter<T> Compare<T, TValue>(Expression<Func<T, TValue>> member, TValue value, CompareOp op = CompareOp.Eq) where T : class where TValue : notnull
        => FilterValue.Optioned(value).Match<Filter<T>>(
            Some: held => new Filter<T>.Compare(ColumnRef.Of(member), op, held),
            None: () => op is CompareOp.Eq ? new Filter<T>.IsNull(ColumnRef.Of(member)) : new Filter<T>.Any([]));

    public static Filter<T> In<T, TValue>(Expression<Func<T, TValue>> member, Seq<TValue> values) where T : class where TValue : notnull
        => (values.Map(static value => FilterValue.Optioned(value)).Strict(), ColumnRef.Of(member)) switch {
            (var lowered, var column) when lowered.Exists(static held => held.IsNone) => lowered.Somes() switch {
                { IsEmpty: true } => new Filter<T>.IsNull(column),
                var present => new Filter<T>.In(column, present) | new Filter<T>.IsNull(column),
            },
            (var lowered, var column) => new Filter<T>.In(column, lowered.Somes()),
        };

    public static Filter<T> IsNull<T, TValue>(Expression<Func<T, Option<TValue>>> member) where T : class => new Filter<T>.IsNull(ColumnRef.Of(member));

    public static Filter<T> IsNull<T>(ColumnRef<T> column) where T : class => new Filter<T>.IsNull(column);
}
