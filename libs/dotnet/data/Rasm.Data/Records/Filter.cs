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
[UnionTag<FilterValue.Flag>(0), UnionTag<FilterValue.Integer>(1), UnionTag<FilterValue.Real>(2), UnionTag<FilterValue.Exact>(3), UnionTag<FilterValue.Text>(4)]
[UnionTag<FilterValue.Uuid>(5), UnionTag<FilterValue.Timestamp>(6), UnionTag<FilterValue.CalendarDate>(7), UnionTag<FilterValue.Binary>(8), UnionTag<FilterValue.Choice>(9)]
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
        };

    internal static FilterValue Of(object value)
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
            _ => StoreCodec.KeyedBy(value.GetType())
                .Bind(arguments => Optional(typeof(IConvertible<>).MakeGenericType(arguments[1]).GetMethod(nameof(IConvertible<object>.ToValue))?.Invoke(value, null)))
                .Map(Of)
                .IfNone(() => throw new ArgumentException($"{value.GetType()} lowers to no filter value", nameof(value))),
        };
}

public sealed record ColumnRef<T> where T : class {
    internal static ParameterExpression Row { get; } = Expression.Parameter(typeof(T), "row");

    internal ColumnRef(PropertyInfo member) => Member = member;

    internal PropertyInfo Member { get; }

    public string MemberName => Member.Name;

    internal MemberExpression Access => Expression.MakeMemberAccess(Row, Member);

    internal static ColumnRef<T> Named(string memberName)
        => Optional(typeof(T).GetProperty(memberName))
            .Map(static member => new ColumnRef<T>(member))
            .IfNone(() => throw new MessagePackSerializationException($"{typeof(T)} declares no property {memberName}"));

    internal Fin<Expression> Constant(Option<FilterValue> value, MappingSchema mapping)
        => Try.lift(Expression () => Expression.Constant(mapping.ChangeType(value.Map(static held => held.Clr).ValueUnsafe(), Member.PropertyType), Member.PropertyType))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Column: MemberName, Value: value), inner: error));
}

public closed record Filter<T> where T : class {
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
    private static readonly MethodInfo s_property = ((Func<object?, string, object?>)Sql.Property<object?>).Method;

    public sealed record All(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Any(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Not(Filter<T> Term) : Filter<T>;

    public sealed record Compare(ColumnRef<T> Column, CompareOp Op, FilterValue Value) : Filter<T>;

    public sealed record In(ColumnRef<T> Column, Seq<FilterValue> Values) : Filter<T>;

    public sealed record IsNull(ColumnRef<T> Column) : Filter<T>;

    public static Filter<T> operator &(Filter<T> left, Filter<T> right) => left is All { Terms: var terms } ? new All(terms.Add(right)) : new All([left, right]);

    public static Filter<T> operator |(Filter<T> left, Filter<T> right) => left is Any { Terms: var terms } ? new Any(terms.Add(right)) : new Any([left, right]);

    public static Filter<T> operator !(Filter<T> term) => new Not(term);

    internal (string Case, Seq<Filter<T>> Terms, Option<ColumnRef<T>> Column, CompareOp Op, Seq<FilterValue> Values) Wire
        => this switch {
            All { Terms: var terms } => (nameof(All), terms, None, default, []),
            Any { Terms: var terms } => (nameof(Any), terms, None, default, []),
            Not { Term: var term } => (nameof(Not), [term], None, default, []),
            Compare { Column: var column, Op: var op, Value: var value } => (nameof(Compare), [], column, op, [value]),
            In { Column: var column, Values: var values } => (nameof(In), [], column, default, values),
            IsNull { Column: var column } => (nameof(IsNull), [], column, default, []),
        };

    internal static Filter<T> Read((string Case, Seq<Filter<T>> Terms, Option<ColumnRef<T>> Column, CompareOp Op, Seq<FilterValue> Values) wire)
        => (wire.Case switch {
            nameof(All) => Some<Filter<T>>(new All(wire.Terms)),
            nameof(Any) => Some<Filter<T>>(new Any(wire.Terms)),
            nameof(Not) => wire.Terms.Head.Map(Filter<T> (term) => new Not(term)),
            nameof(Compare) => from column in wire.Column
                               from value in wire.Values.Head
                               select (Filter<T>)new Compare(column, wire.Op, value),
            nameof(In) => wire.Column.Map(Filter<T> (column) => new In(column, wire.Values)),
            nameof(IsNull) => wire.Column.Map(Filter<T> (column) => new IsNull(column)),
            _ => None,
        }).IfNone(() => throw new MessagePackSerializationException($"{wire.Case} names no case of {typeof(Filter<T>)}"));

    public Fin<Expression<Func<T, bool>>> Predicate(MappingSchema mapping) => Lowered(mapping).Map(static body => Expression.Lambda<Func<T, bool>>(body, ColumnRef<T>.Row));

    private static Fin<Expression> Compared(ColumnRef<T> column, CompareOp op, FilterValue value, MappingSchema mapping)
        => column.Constant(value, mapping).Bind(constant => Try.lift(Fin<Expression> () => (op, value, Textual: column.Member.PropertyType == typeof(string)) switch {
            (CompareOp.Eq, _, _) => Expression.Equal(column.Access, constant),
            (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, FilterValue.Text, true) => Expression.Call(column.Access, s_texts[op], constant),
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Text, true)
                => Expression.MakeBinary(s_orders[op], Expression.Call(s_ordinal, column.Access, constant), Expression.Constant(0)),
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge,
                FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text or FilterValue.Timestamp or FilterValue.CalendarDate, _)
                => Expression.MakeBinary(s_orders[op], column.Access, constant),
            (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, _, _)
                or (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Flag or FilterValue.Uuid or FilterValue.Binary or FilterValue.Choice, _)
                => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Op: op, Value: value)),
        })
            .Run()
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Invalid, (Column: column.MemberName, Op: op, Value: value), inner: error) : error));

    private Fin<Expression> Lowered(MappingSchema mapping)
        => this switch {
            All { Terms: var terms } => terms.Traverse(term => term.Lowered(mapping)).As().Map(static bodies => bodies.Fold<Expression>(Expression.Constant(true), Expression.AndAlso)),
            Any { Terms: var terms } => terms.Traverse(term => term.Lowered(mapping)).As().Map(static bodies => bodies.Fold<Expression>(Expression.Constant(false), Expression.OrElse)),
            Not { Term: var term } => term.Lowered(mapping).Map<Expression>(Expression.Not),
            Compare { Column: var column, Op: var op, Value: var value } => Compared(column, op, value, mapping),
            In { Column: var column, Values: var values } => new Any(values.Map(Filter<T> (value) => new Compare(column, CompareOp.Eq, value))).Lowered(mapping),
            IsNull { Column: var column } => Expression.Equal(Expression.Call(s_property, ColumnRef<T>.Row, Expression.Constant(column.MemberName)), Expression.Constant(null)),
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
        => new Filter<T>.Compare(ColumnRef.Of(member), op, FilterValue.Of(value));

    public static Filter<T> In<T, TValue>(Expression<Func<T, TValue>> member, Seq<TValue> values) where T : class where TValue : notnull
        => new Filter<T>.In(ColumnRef.Of(member), values.Map(static value => FilterValue.Of(value)));

    public static Filter<T> IsNull<T, TValue>(Expression<Func<T, Option<TValue>>> member) where T : class => new Filter<T>.IsNull(ColumnRef.Of(member));
}
