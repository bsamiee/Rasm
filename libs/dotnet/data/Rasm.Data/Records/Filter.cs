using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Mapping;
using MessagePack;
using NodaTime;

namespace Rasm.Data.Records;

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

[MessagePackObject(true)]
[UnionTag<Flag>(0)]
[UnionTag<Integer>(1)]
[UnionTag<Real>(2)]
[UnionTag<Exact>(3)]
[UnionTag<Text>(4)]
[UnionTag<Uuid>(5)]
[UnionTag<Timestamp>(6)]
[UnionTag<CalendarDate>(7)]
[UnionTag<Binary>(8)]
[UnionTag<Choice>(9)]
[UnionTag<Span>(10)]
public closed record FilterValue {
    public sealed record Flag(bool Value) : FilterValue;

    public sealed record Integer(long Value) : FilterValue;

    public sealed record Real(double Value) : FilterValue;

    public sealed record Exact(decimal Value) : FilterValue;

    public sealed record Text(string Value) : FilterValue;

    public sealed record Uuid(Guid Value) : FilterValue;

    public sealed record Timestamp(Instant Value) : FilterValue;

    public sealed record CalendarDate(LocalDate Value) : FilterValue;

    public sealed record Binary(ImmutableArray<byte> Value) : FilterValue;

    public sealed record Choice(string Name, long Ordinal) : FilterValue;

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

    internal static Option<FilterValue> Optioned(object value)
        => value is IOptional optional ? optional.MatchUntyped(static inner => Optional(inner).Map(Of), static () => Option<FilterValue>.None) : Of(value);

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
            byte[] bytes => new Binary([.. bytes]),
            Enum choice => new Choice(choice.ToString(), Convert.ToInt64(choice, CultureInfo.InvariantCulture)),
            NodaTime.Duration span => new Span(span),
            _ => StoreCodec.KeyedBy(value.GetType())
                .Bind(arguments => Optional(typeof(IConvertible<>).MakeGenericType(arguments[1]).GetMethod(nameof(IConvertible<>.ToValue))?.Invoke(value, parameters: null)))
                .Map(Of)
                .IfNone(() => throw new ArgumentException($"{value.GetType()} lowers to no filter value", nameof(value))),
        };
}

[MessagePackObject]
internal readonly record struct ColumnSurrogate<TRow>([property: Key(0)] string MemberName) : IMessagePackSurrogate<ColumnRef<TRow>, ColumnSurrogate<TRow>> where TRow : class {
    public ColumnSurrogate<TRow> ToSurrogate(ColumnRef<TRow> value) => new(value.MemberName);

    public ColumnRef<TRow> ToTarget() => ColumnRef<TRow>.Named(MemberName);
}

public sealed record ColumnRef<T> where T : class {
    private static readonly HashMap<CompareOp, ExpressionType> s_orders = HashMap(
        (CompareOp.Lt, ExpressionType.LessThan),
        (CompareOp.Le, ExpressionType.LessThanOrEqual),
        (CompareOp.Gt, ExpressionType.GreaterThan),
        (CompareOp.Ge, ExpressionType.GreaterThanOrEqual));
    private static readonly HashMap<CompareOp, MethodInfo> s_texts = HashMap(
        (CompareOp.Contains, ((Func<string, bool>)string.Empty.Contains).Method),
        (CompareOp.StartsWith, ((Func<string, bool>)string.Empty.StartsWith).Method),
        (CompareOp.EndsWith, ((Func<string, bool>)string.Empty.EndsWith).Method));
    private static readonly MethodInfo s_ordinal = ((Func<string, string, int>)string.CompareOrdinal).Method;

    internal ColumnRef(PropertyInfo member) => Member = member;

    internal PropertyInfo Member { get; }

    public string MemberName => Member.Name;

    internal Expression<Func<T, object?>> Selector {
        get {
            ParameterExpression row = Expression.Parameter(typeof(T), "row");
            return Expression.Lambda<Func<T, object?>>(Expression.Convert(Access(row), typeof(object)), row);
        }
    }

    internal MemberExpression Access(ParameterExpression row) => Expression.MakeMemberAccess(row, Member);

    internal static ColumnRef<T> Named(string memberName)
        => Optional(typeof(T).GetProperty(memberName))
            .Map(static member => new ColumnRef<T>(member))
            .IfNone(() => throw new MessagePackSerializationException($"{typeof(T)} declares no property {memberName}"));

    internal Fin<Expression> Constant(Option<FilterValue> value, MappingSchema mapping)
        => Try.lift(Expression () => Expression.Constant(
                mapping.ChangeType(
                    value.Map(held => mapping.ChangeType(held.Clr, Member.PropertyType is { IsGenericType: true } type && type.GetGenericTypeDefinition() == typeof(Option<>)
                        ? type.GenericTypeArguments[0]
                        : Nullable.GetUnderlyingType(Member.PropertyType) ?? Member.PropertyType)).ValueUnsafe(),
                    Member.PropertyType),
                Member.PropertyType))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Column: MemberName, Value: value), inner: error));

    internal Fin<Expression> Compared(ParameterExpression row, CompareOp op, FilterValue value, MappingSchema mapping)
        => Constant(value, mapping).Bind(constant => Try.lift(Fin<Expression> () => (op, value, Textual: Member.PropertyType == typeof(string)) switch {
            (CompareOp.Eq, _, _) => Expression.Equal(Access(row), constant),
            (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, FilterValue.Text, true) => Expression.Call(Access(row), s_texts[op], constant),
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Text, true)
                => Expression.MakeBinary(s_orders[op], Expression.Call(s_ordinal, Access(row), constant), Expression.Constant(0)),
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge,
                FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text or FilterValue.Timestamp or FilterValue.CalendarDate or FilterValue.Span, _)
                => Expression.MakeBinary(s_orders[op], Access(row), constant),
            (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, _, _)
                or (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Flag or FilterValue.Uuid or FilterValue.Binary or FilterValue.Choice, _)
                => Fault.Of(DataReason.Invalid, (Column: MemberName, Op: op, Value: value)),
        })
            .Run()
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Invalid, (Column: MemberName, Op: op, Value: value), inner: error) : error));
}

[MessagePackObject]
internal readonly record struct FilterSurrogate<TRow>(
    [property: Key(0)] Option<Seq<Filter<TRow>>> All = default,
    [property: Key(1)] Option<Seq<Filter<TRow>>> Any = default,
    [property: Key(2)] Option<Filter<TRow>> Not = default,
    [property: Key(3)] Option<(ColumnRef<TRow> Column, CompareOp Op, FilterValue Value)> Compare = default,
    [property: Key(4)] Option<(ColumnRef<TRow> Column, Seq<FilterValue> Values)> In = default,
    [property: Key(5)] Option<ColumnRef<TRow>> IsNull = default) : IMessagePackSurrogate<Filter<TRow>, FilterSurrogate<TRow>> where TRow : class {
    public FilterSurrogate<TRow> ToSurrogate(Filter<TRow> value)
        => value switch {
            Filter<TRow>.All { Terms: var terms } => new(All: terms),
            Filter<TRow>.Any { Terms: var terms } => new(Any: terms),
            Filter<TRow>.Not { Term: var term } => new(Not: term),
            Filter<TRow>.Compare { Column: var column, Op: var op, Value: var held } => new(Compare: (column, op, held)),
            Filter<TRow>.In { Column: var column, Values: var values } => new(In: (column, values)),
            Filter<TRow>.IsNull { Column: var column } => new(IsNull: column),
        };

    public Filter<TRow> ToTarget()
        => (All.Map(static Filter<TRow> (terms) => new Filter<TRow>.All(terms))
                || Any.Map(static Filter<TRow> (terms) => new Filter<TRow>.Any(terms))
                || Not.Map(static Filter<TRow> (term) => new Filter<TRow>.Not(term))
                || Compare.Map(static Filter<TRow> (held) => new Filter<TRow>.Compare(held.Column, held.Op, held.Value))
                || In.Map(static Filter<TRow> (held) => new Filter<TRow>.In(held.Column, held.Values))
                || IsNull.Map(static Filter<TRow> (column) => new Filter<TRow>.IsNull(column)))
            .IfNone(static () => throw new MessagePackSerializationException($"{typeof(Filter<TRow>)} arrived without a case"));
}

public closed record Filter<T> where T : class {
    private static readonly MethodInfo s_absent = ((Func<object?, bool>)FilterSql.Absent).Method.GetGenericMethodDefinition();

    public sealed record All(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Any(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Not(Filter<T> Term) : Filter<T>;

    public sealed record Compare(ColumnRef<T> Column, CompareOp Op, FilterValue Value) : Filter<T>;

    public sealed record In(ColumnRef<T> Column, Seq<FilterValue> Values) : Filter<T>;

    public sealed record IsNull(ColumnRef<T> Column) : Filter<T>;

    public static Filter<T> operator &(Filter<T> left, Filter<T> right) => left is All { Terms: var terms } ? new All(terms.Add(right)) : new All([left, right]);

    public static Filter<T> operator |(Filter<T> left, Filter<T> right) => left is Any { Terms: var terms } ? new Any(terms.Add(right)) : new Any([left, right]);

    public static Filter<T> operator !(Filter<T> term) => new Not(term);

    public Fin<Expression<Func<T, bool>>> Predicate(MappingSchema mapping) {
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        return Lowered(mapping, row).Map(body => Expression.Lambda<Func<T, bool>>(body, row));
    }

    private Fin<Expression> Lowered(MappingSchema mapping, ParameterExpression row)
        => this switch {
            All { Terms: var terms } => terms.Traverse(term => term.Lowered(mapping, row)).As().Map(static bodies => bodies.Fold<Seq, Expression, Expression>(Expression.Constant(true), Expression.AndAlso)),
            Any { Terms: var terms } => terms.Traverse(term => term.Lowered(mapping, row)).As().Map(static bodies => bodies.Fold<Seq, Expression, Expression>(Expression.Constant(false), Expression.OrElse)),
            Not { Term: var term } => term.Lowered(mapping, row).Map<Expression>(Expression.Not),
            Compare { Column: var column, Op: var op, Value: var value } => column.Compared(row, op, value, mapping),
            In { Column: var column, Values: var values } => new Any(values.Map(Filter<T> (value) => new Compare(column, CompareOp.Eq, value))).Lowered(mapping, row),
            IsNull { Column: var column } => Expression.Call(s_absent.MakeGenericMethod(column.Member.PropertyType), column.Access(row)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColumnRef {
    public static ColumnRef<T> Of<T, TValue>(Expression<Func<T, TValue>> member) where T : class
        => Stripped(member.Body) is MemberExpression { Member: PropertyInfo property, Expression: var source } && source == member.Parameters[0]
            ? new ColumnRef<T>(property)
            : throw new ArgumentException($"{member} reads no property of its parameter", nameof(member));

    private static Expression Stripped(Expression body)
        => body is UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } ? Stripped(operand) : body;
}

public static class Filter {
    public static Filter<T> Compare<T, TValue>(Expression<Func<T, TValue>> member, TValue value, CompareOp op = CompareOp.Eq) where T : class where TValue : notnull
        => (FilterValue.Optioned(value), op) switch {
            ( { IsSome: true } held, _) => new Filter<T>.Compare(ColumnRef.Of(member), op, (FilterValue)held),
            (_, CompareOp.Eq) => new Filter<T>.IsNull(ColumnRef.Of(member)),
            _ => new Filter<T>.Any([]),
        };

    public static Filter<T> In<T, TValue>(Expression<Func<T, TValue>> member, Seq<TValue> values) where T : class where TValue : notnull
        => values.Map(static value => FilterValue.Optioned(value)) switch {
            var lowered when lowered.Exists(static held => held.IsNone) => new Filter<T>.In(ColumnRef.Of(member), lowered.Somes()) | new Filter<T>.IsNull(ColumnRef.Of(member)),
            var lowered => new Filter<T>.In(ColumnRef.Of(member), lowered.Somes()),
        };

    public static Filter<T> IsNull<T, TValue>(Expression<Func<T, Option<TValue>>> member) where T : class => new Filter<T>.IsNull(ColumnRef.Of(member));
}

file static class FilterSql {
    [Sql.Expression("{0} IS NULL", ServerSideOnly = true, IsPredicate = true)]
    internal static bool Absent<TValue>(TValue value) => throw new ServerSideOnlyException(nameof(Absent));
}
