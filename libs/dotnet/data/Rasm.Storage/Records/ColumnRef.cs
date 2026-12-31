using System.Collections.Generic;
using System.ComponentModel;
using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Expressions;
using LinqToDB.Mapping;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColumnRef<T> where T : class {
    private static readonly FrozenDictionary<string, ColumnRef<T>> s_columns = ColumnRef.Properties(typeof(T))
        .GroupBy(static member => member.Name, StringComparer.Ordinal)
        .Select(static members => members.Take(2).ToArray())
        .Where(static members => members is [{ GetMethod: { } getter }]
            && (getter.GetBaseDefinition() != getter
                || getter.DeclaringType?.BaseType?.GetMember(members[0].Name, MemberTypes.Property, BindingFlags.Instance | BindingFlags.Public) is null or []))
        .ToFrozenDictionary(static members => members[0].Name, static members => new ColumnRef<T>(members[0]), StringComparer.Ordinal);

    private readonly Lazy<Func<T, object?>> _read;
    private readonly Func<object, object> _create;

    public Expression<Func<T, object?>> Selector { get; }
    internal PropertyInfo Member { get; }
    internal Type Leaf { get; }
    private Type Unwrapped { get; }

    private ColumnRef(PropertyInfo member) {
        Member = member;
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        Selector = Expression.Lambda<Func<T, object?>>(Expression.Convert(Access(row), typeof(object)), row);
        Unwrapped = StoreSchema.Underlying(member.PropertyType);
        (Leaf, _create) = StoreCodec.KeyedBy(Unwrapped).Match(
            Some: static types => (types[1], StoreCodec.Closed<Func<object, object>>(ColumnRef.s_fromKey, types)),
            None: () => (Unwrapped, new Func<object, object>(identity)));
        _read = new(Selector.Compile);
    }

    public string MemberName => Member.Name;

    // --- [RESOLUTION]

    internal static Fin<ColumnRef<T>> Named(string memberName)
        => memberName is not null && s_columns.TryGetValue(memberName, out ColumnRef<T>? column)
            ? column
            : Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: memberName));

    internal static Fin<ColumnRef<T>> SearchNamed(string name)
        => name switch {
            null => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: name)),
            _ when s_columns.TryGetValue(name, out ColumnRef<T>? exact) => exact,
            _ when s_columns.Values.Where(column => StringComparer.OrdinalIgnoreCase.Equals(column.MemberName, name)).Take(2).ToArray() is [var match] => match,
            _ => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: name)),
        };

    internal static ColumnRef<T> Of(PropertyInfo property)
        => s_columns.TryGetValue(property.Name, out ColumnRef<T>? column) && column.Member.HasSameMetadataDefinitionAs(property)
            ? column
            : throw new ArgumentException($"{property} is not an unambiguous readable column of {typeof(T)}", nameof(property));

    internal bool IsNullable(ColumnDescriptor column) => Member.PropertyType != Unwrapped || column.CanBeNull;

    private static bool IsExact(Type type) => type == typeof(decimal) || type == typeof(ulong) || (type.IsEnum && type.GetEnumUnderlyingType() == typeof(ulong));

    internal bool IsTextualExact(ColumnDescriptor column, MappingSchema mapping)
        => (IsExact(Leaf) || IsExact(StoreSchema.Underlying(column.GetConvertedDbDataType().SystemType)))
            && (column.IsText || (column.GetDbDataType(completeDataType: true).DataType switch {
                DataType.Undefined => mapping.GetDataType(Leaf).Type.DataType,
                var type => type,
            }) is DataType.NVarChar or DataType.VarChar or DataType.Text or DataType.NChar or DataType.Char);

    internal bool Supports(CompareOp op)
        => op is CompareOp.Eq || (op.IsTextual && Unwrapped == typeof(string))
            || (op.IsOrdered && !Leaf.IsEnum && (Leaf == typeof(NodaTime.Instant) || Leaf == typeof(NodaTime.LocalDate) || Leaf == typeof(NodaTime.Duration)
                || Type.GetTypeCode(Leaf) is TypeCode.String or (>= TypeCode.Char and <= TypeCode.Decimal)));

    // --- [CONVERSION]

    internal Fin<Option<FilterValue>> ReadValue(T row)
        => Try.lift(() => FilterValue.Optioned(_read.Value(row))).Run()
            .MapFail(error => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName), inner: error));

    internal Option<FilterValue> Lowered(object? value)
        => FilterValue.Optioned(value).Map(held => held switch {
            long number when Leaf.IsEnum => FilterValue.Of(Enum.ToObject(Leaf, number)),
            decimal number when Leaf.IsEnum => FilterValue.Of(Enum.ToObject(Leaf, decimal.ToUInt64(number))),
            long letter when Leaf == typeof(char) => FilterValue.Of((char)letter),
            _ => held,
        });

    internal Fin<FilterValue> ParseValue(string text)
        => Try.lift(() => FilterValue.Parse(Leaf, text)).Run()
            .MapFail(error => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: text), inner: error))
            .Bind(Validated);

    public Fin<FilterValue> Validated(FilterValue value) => WithValue(value, _ => value);

    private Fin<TResult> WithValue<TResult>(FilterValue value, Func<object, TResult> apply)
        => Try.lift(() => apply(_create(value.Scalar(Leaf)))).Run()
            .MapFail(error => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Column: MemberName, Value: value), inner: error));

    internal Fin<(DbDataType Type, object? Value)> ProviderValue(ColumnDescriptor column, FilterValue value, MappingSchema mapping)
        => Converted(value, mapping).Bind(constant => Try.lift(() => {
            DbDataType type = column.GetDbDataType(completeDataType: true);
            Expression bound = column.ApplyConversions(constant, type, includingEnum: true);
            return Expression.Lambda<Func<object?>>(Expression.Convert(bound, typeof(object))).Compile(preferInterpretation: true)() switch {
                DataParameter parameter => (parameter.DbDataType, parameter.Value),
                var scalar => (type, scalar),
            };
        }).Run().MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Value: value), inner: error)));

    // --- [EXPRESSIONS]

    internal MemberExpression Access(ParameterExpression row) => Expression.MakeMemberAccess(row, Member);

    internal Fin<Expression> Constant(Option<FilterValue> value, MappingSchema mapping)
        => mapping.GetEntityDescriptor(typeof(T)).Described(this).Bind(column => value.Match(
            Some: held => Converted(held, mapping),
            None: () => Fault.Unless(
                    Member.PropertyType != Unwrapped || (!Member.PropertyType.IsValueType && column.CanBeNull),
                    StorageReason.Invalid,
                    (Column: MemberName, Value: value))
                .Map<Expression>(_ => Expression.Default(Member.PropertyType))));

    private Fin<Expression> Converted(FilterValue value, MappingSchema mapping)
        => WithValue<Expression>(value, scalar => Member.PropertyType == Unwrapped
            ? Expression.Constant(scalar, Unwrapped)
            : Nullable.GetUnderlyingType(Member.PropertyType) is { } underlying
                ? Expression.Convert(Expression.Constant(scalar, underlying), Member.PropertyType)
                : Expression.Constant(mapping.ChangeType(scalar, Member.PropertyType), Member.PropertyType));

    internal Fin<Expression> Membership(ParameterExpression row, Seq<FilterValue> values, MappingSchema mapping)
        => values.Traverse(value => Converted(value, mapping)).As()
            .Map<Expression>(constants => Expression.Call(
                ColumnRef.s_contains.MakeGenericMethod(Member.PropertyType),
                Expression.NewArrayInit(Member.PropertyType, constants.AsEnumerable()),
                Access(row)));

    internal Fin<Expression> Compared(ParameterExpression row, ColumnDescriptor column, CompareOp op, FilterValue value, MappingSchema mapping)
        => Operands<Expression>(row, op.IsOrdered ? column : null, value, mapping, (access, constant) => op switch {
            CompareOp.Eq => Expression.Equal(access, constant),
            CompareOp.Contains => Expression.Call(access, ColumnRef.s_containsText, constant),
            CompareOp.StartsWith => Expression.Call(access, ColumnRef.s_startsWith, constant),
            CompareOp.EndsWith => Expression.Call(access, ColumnRef.s_endsWith, constant),
            CompareOp.Lt => Ordered(ExpressionType.LessThan, access, constant),
            CompareOp.Le => Ordered(ExpressionType.LessThanOrEqual, access, constant),
            CompareOp.Gt => Ordered(ExpressionType.GreaterThan, access, constant),
            CompareOp.Ge => Ordered(ExpressionType.GreaterThanOrEqual, access, constant),
        });

    private static BinaryExpression Ordered(ExpressionType kind, Expression access, Expression constant)
        => access.Type == typeof(string)
            ? Expression.MakeBinary(kind, Expression.Call(ColumnRef.s_ordinal, access, constant), Expression.Constant(0))
            : Expression.MakeBinary(kind, access, constant);

    internal Fin<(Expression Equal, Expression After)> Seek(ParameterExpression row, ColumnDescriptor column, ListSortDirection order, FilterValue value, MappingSchema mapping)
        => Operands(row, column, value, mapping, (access, bound) => (
            StoreMapping.Equal(access, bound),
            order switch {
                ListSortDirection.Ascending => StoreMapping.GreaterThan(access, bound),
                ListSortDirection.Descending => StoreMapping.LessThan(access, bound),
            }));

    private Fin<TResult> Operands<TResult>(ParameterExpression row, ColumnDescriptor? column, FilterValue value, MappingSchema mapping,
        Func<Expression, Expression, TResult> apply)
        => Converted(value, mapping).Bind(constant => Try.lift(() => column?.ValueConverter is { ToProviderExpression: var store }
                ? apply(StoreMapping.Read(Access(row), column, store.ReturnType), store.GetBody(constant))
                : apply(Access(row), constant))
            .Run()
            .MapFail(error => Fault.Of(StorageReason.Invalid, (Column: MemberName, Value: value), inner: error)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColumnRef {
    internal static readonly MethodInfo s_contains = StoreCodec.Family((Func<IEnumerable<object>, object, bool>)Enumerable.Contains);
    internal static readonly MethodInfo s_ordinal = ((Func<string, string, int>)string.CompareOrdinal).Method;
    internal static readonly MethodInfo s_containsText = ((Func<string, bool>)"".Contains).Method;
    internal static readonly MethodInfo s_startsWith = ((Func<string, bool>)"".StartsWith).Method;
    internal static readonly MethodInfo s_endsWith = ((Func<string, bool>)"".EndsWith).Method;
    internal static readonly MethodInfo s_fromKey = StoreCodec.Family(FromKey<StorageReason, string, ValidationError>);

    private static object FromKey<TValue, TKey, TError>(object key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => StoreCodec.FromKey<TValue, TKey, TError>((TKey)key);

    internal static Seq<PropertyInfo> Properties(Type row)
        => toSeq(row
            .GetProperties(BindingFlags.Instance | BindingFlags.Public)
            .Where(static member => member is { GetMethod.IsPublic: true, PropertyType: { IsByRefLike: false, IsByRef: false, IsPointer: false, IsFunctionPointer: false } }
                && member.GetIndexParameters() is []))
            .Strict();

    public static ColumnRef<T> Of<T, TValue>(Expression<Func<T, TValue>> member) where T : class
        => Read<T>(member.Body, member.Parameters[0]) ?? throw new ArgumentException($"{member} reads no property of its parameter", nameof(member));

    internal static ColumnRef<T>? Read<T>(Expression body, ParameterExpression row) where T : class
        => body switch {
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand }
                when Type.GetTypeCode(StoreSchema.Underlying(body.Type)) is var held
                    && (held is TypeCode.Object || held >= Type.GetTypeCode(StoreSchema.Underlying(operand.Type))) => Read<T>(operand, row),
            MemberExpression { Member: PropertyInfo property, Expression: var source } when source == row => ColumnRef<T>.Of(property),
            MemberExpression { Member.Name: nameof(Nullable<>.Value), Expression: { } source } when Nullable.GetUnderlyingType(source.Type) is not null
                => Read<T>(source, row),
            _ => null,
        };
}
