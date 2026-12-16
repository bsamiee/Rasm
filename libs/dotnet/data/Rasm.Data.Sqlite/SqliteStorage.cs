using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;
using Rasm.Data.Records;

namespace Rasm.Data.Sqlite;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class StrictType {
    public static readonly StrictType Int = new(nameof(Int).ToUpperInvariant(), typeof(long), DataType.Int64);
    public static readonly StrictType Integer = new(nameof(Integer).ToUpperInvariant(), typeof(long), DataType.Int64);
    public static readonly StrictType Real = new(nameof(Real).ToUpperInvariant(), typeof(double), DataType.Double);
    public static readonly StrictType Text = new(nameof(Text).ToUpperInvariant(), typeof(string), DataType.NVarChar);
    public static readonly StrictType Blob = new(nameof(Blob).ToUpperInvariant(), typeof(byte[]), DataType.VarBinary);
    public static readonly StrictType Any = new(nameof(Any).ToUpperInvariant(), typeof(object), DataType.Undefined);

    public Type Stored { get; }

    public DataType Kind { get; }
}

internal sealed record IndexRow(long RowId);

internal sealed record VectorRow(long RowId, byte[] Embedding, double Distance, long K);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteStorage {

    // --- [CONVERSIONS]

    private static readonly Func<Guid, byte[]> s_uuid = static id => id.ToByteArray(bigEndian: true);
    private static readonly Func<Instant, long> s_instant = static instant => instant.ToUnixTimeTicks();
    private static readonly Func<LocalDate, string> s_date = LocalDatePattern.Iso.Format;
    private static readonly Func<decimal, string> s_exact = static exact => exact.ToString(CultureInfo.InvariantCulture);
    private static readonly Func<long, string> s_whole = static whole => whole.ToString(CultureInfo.InvariantCulture);
    private static readonly Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> s_columns = [
        .. Native(StrictType.Integer, typeof(bool), typeof(sbyte), typeof(byte), typeof(short), typeof(ushort), typeof(int), typeof(uint), typeof(long)),
        .. Native(StrictType.Real, typeof(float), typeof(double)),
        .. Native(StrictType.Text, typeof(string), typeof(char)),
        .. Native(StrictType.Blob, typeof(byte[])),
        Stored(StrictType.Blob, s_uuid, static bytes => new Guid(bytes, bigEndian: true), Blob),
        Stored(StrictType.Integer, s_instant, Instant.FromUnixTimeTicks, s_whole),
        Stored(StrictType.Text, s_date, static text => LocalDatePattern.Iso.Parse(text).Value, Text),
        Stored(StrictType.Integer, static (NodaTime.Duration span) => span.ToInt64Nanoseconds(), static nanoseconds => NodaTime.Duration.FromNanoseconds(nanoseconds), s_whole),
        Stored<ReadOnlyMemory<float>, byte[]>(StrictType.Blob, Bytes, static bytes => MemoryMarshal.Cast<byte, float>(bytes).ToArray(), Blob),
        Stored<float[], byte[]>(StrictType.Blob, static vector => Bytes(vector), static bytes => MemoryMarshal.Cast<byte, float>(bytes).ToArray(), Blob),
        Stored(StrictType.Text, s_exact, static text => decimal.Parse(text, CultureInfo.InvariantCulture), Text),
        Stored(StrictType.Text, static (ulong whole) => whole.ToString(CultureInfo.InvariantCulture), static text => ulong.Parse(text, CultureInfo.InvariantCulture), Text),
        Stored<ImmutableArray<byte>, byte[]>(StrictType.Blob, static bytes => ImmutableCollectionsMarshal.AsArray(bytes) ?? [], ImmutableCollectionsMarshal.AsImmutableArray, Blob),
    ];
    private static readonly FrozenDictionary<Type, StrictType> s_types = s_columns.ToFrozenDictionary(static row => row.Member, static row => row.Type);

    internal static MappingSchema Schema { get; } = new FluentMappingBuilder(s_columns
            .Fold(new MappingSchema(), static (schema, row) => row.Registered(schema))
            .SetConverter<Guid, Guid>(static id => new Guid(id.ToByteArray(), bigEndian: true), ConversionType.FromDatabase))
        .Entity<SqliteObject>()
        .HasTableName("_schema")
        .HasPrimaryKey(static held => held.Kind, 0)
        .HasPrimaryKey(static held => held.Owner, 1)
        .HasPrimaryKey(static held => held.Name, 2)
        .Build()
        .MappingSchema;

    internal static Fin<StrictType> Declared(ColumnDescriptor column)
        => Optional(column.DbType).Match<Fin<StrictType>>(
            Some: stated => StrictType.TryGet(stated, out StrictType? type) ? type : Fault.Of(DataReason.Invalid, (Entity: column.EntityDescriptor.ObjectType, Member: column.MemberName, DbType: stated)),
            None: () => Stages(Optional(column.ValueConverter).Map(static held => held.ToProviderExpression.ReturnType).IfNone(column.MemberType))
                .Last
                .Bind(Typed)
                .ToFin(Fault.Of(DataReason.Invalid, (Entity: column.EntityDescriptor.ObjectType, Member: column.MemberName, column.MemberType))));

    internal static MappingSchema Converted(MappingSchema mapping, Type member)
        => Stages(member) switch {
            { Count: > 1 } stages => stages.Last
                .Bind(Typed)
                .Map(type => mapping
                    .SetConvertExpression(member, typeof(DataParameter), Through(member, typeof(DataParameter), value => new DataParameter(
                        name: null,
                        stages.Tail.Add(type.Stored).Fold(Optional(value), (held, stage) => held.Bind(item => Optional(mapping.ChangeType(item, stage)))).ValueUnsafe(),
                        type.Kind)))
                    .SetConvertExpression(type.Stored, member, Through(type.Stored, member, value => stages.Rev().Fold(value, (held, stage) => mapping.ChangeType(held, stage)))))
                .IfNone(mapping),
            _ => mapping,
        };

    internal static byte[] Bytes(ReadOnlyMemory<float> vector) => MemoryMarshal.AsBytes(vector.Span).ToArray();

    private static Option<StrictType> Typed(Type leaf) => leaf.IsEnum ? StrictType.Integer : s_types.TryGetValue(leaf, out StrictType? type) ? Some(type) : None;

    private static Seq<Type> Stages(Type member)
        => (Nullable.GetUnderlyingType(member), member) switch {
            ( { } inner, _) => Stages(inner),
            (null, { IsGenericType: true, GenericTypeArguments: [{ IsValueType: true } inner] }) when member.GetGenericTypeDefinition() == typeof(Option<>)
                => Stages(inner).Cons(typeof(Nullable<>).MakeGenericType(inner)).Cons(member),
            (null, { IsGenericType: true, GenericTypeArguments: [var inner] }) when member.GetGenericTypeDefinition() == typeof(Option<>) => Stages(inner).Cons(member),
            (null, _) => toSeq(member.GetInterfaces())
                .Find(static face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IConvertible<>))
                .Map(face => Stages(face.GenericTypeArguments[0]).Cons(member))
                .IfNone([member]),
        };

    private static Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> Native(StrictType type, params ReadOnlySpan<Type> members)
        => toSeq(members.ToArray()).Map(member => (Member: member, Type: type, Registered: new Func<MappingSchema, MappingSchema>(static schema => schema)));

    private static (Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered) Stored<TValue, TStored>(StrictType type, Func<TValue, TStored> to,
        Func<TStored, TValue> from, Func<TStored, string> literal) where TValue : notnull
        => (typeof(TValue), type, schema => fun(() => schema.AddScalarType(typeof(TValue), type.Kind))().Return(() => schema
            .SetConverter(to)
            .SetConverter(from)
            .SetConverter<TValue, DataParameter>(value => new DataParameter(name: null, to(value), type.Kind))
            .SetValueToSqlConverter(typeof(TValue), (text, _, value) => text.Append(literal(to((TValue)value))))));

    private static LambdaExpression Through(Type from, Type to, Func<object?, object?> convert) {
        ParameterExpression held = Expression.Parameter(from, "held");
        return Expression.Lambda(Expression.Convert(Expression.Invoke(Expression.Constant(convert), Expression.Convert(held, typeof(object))), to), held);
    }

    // --- [LITERALS]

    extension(string text) {
        internal string Quoted(char mark = '"') => $"{mark}{text.Replace(new string(mark, 1), new string(mark, 2), StringComparison.Ordinal)}{mark}";
    }

    internal static Fin<string> Literal(FilterValue value, ColumnDescriptor column)
        => value switch {
            FilterValue.Flag { Value: var flag } => flag ? "1" : "0",
            FilterValue.Integer { Value: var integer } => s_whole(integer),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Real => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
            FilterValue.Exact { Value: var exact } => Text(s_exact(exact)),
            FilterValue.Text { Value: var text } => Text(text),
            FilterValue.Uuid { Value: var id } => Blob(s_uuid(id)),
            FilterValue.Timestamp { Value: var instant } => s_whole(s_instant(instant)),
            FilterValue.CalendarDate { Value: var date } => Text(s_date(date)),
            FilterValue.Binary { Value: var bytes } => Blob(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => Declared(column).Map(type => type.Kind is DataType.Int64 ? s_whole(ordinal) : Text(name)),
        };

    private static string Text(string value) => value.Quoted('\'');

    private static string Blob(byte[] bytes) => $"X'{Convert.ToHexString(bytes)}'";
}
