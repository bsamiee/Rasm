using System.Globalization;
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
    public static readonly StrictType Int = new(nameof(Int).ToUpperInvariant(), DataType.Int64);
    public static readonly StrictType Integer = new(nameof(Integer).ToUpperInvariant(), DataType.Int64);
    public static readonly StrictType Real = new(nameof(Real).ToUpperInvariant(), DataType.Double);
    public static readonly StrictType Text = new(nameof(Text).ToUpperInvariant(), DataType.NVarChar);
    public static readonly StrictType Blob = new(nameof(Blob).ToUpperInvariant(), DataType.VarBinary);
    public static readonly StrictType Any = new(nameof(Any).ToUpperInvariant(), DataType.Undefined);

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
    private static readonly Func<NodaTime.Duration, long> s_span = static span => span.ToInt64Nanoseconds();
    private static readonly Func<decimal, string> s_exact = static exact => exact.ToString(CultureInfo.InvariantCulture);
    private static readonly Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> s_columns = [
        .. Native(StrictType.Integer, typeof(bool), typeof(sbyte), typeof(byte), typeof(short), typeof(ushort), typeof(int), typeof(uint), typeof(long)),
        .. Native(StrictType.Real, typeof(float), typeof(double)),
        .. Native(StrictType.Text, typeof(string), typeof(char)),
        .. Native(StrictType.Blob, typeof(byte[])),
        Stored(StrictType.Blob, s_uuid, static (byte[] bytes) => new Guid(bytes, bigEndian: true)),
        Stored(StrictType.Blob, static bytes => bytes, static (byte[] bytes) => new ReadOnlyMemory<byte>(bytes)),
        Stored(StrictType.Blob, static bytes => bytes.AsMemory(), static (byte[] bytes) => ImmutableCollectionsMarshal.AsImmutableArray(bytes)),
        Stored(StrictType.Blob, Bytes, static (byte[] bytes) => new ReadOnlyMemory<float>(MemoryMarshal.Cast<byte, float>(bytes).ToArray())),
        Stored(StrictType.Blob, static vector => Bytes(vector), static (byte[] bytes) => MemoryMarshal.Cast<byte, float>(bytes).ToArray()),
        Stored(StrictType.Integer, s_instant, static (long ticks) => Instant.FromUnixTimeTicks(ticks)),
        Stored(StrictType.Integer, s_span, static (long nanoseconds) => NodaTime.Duration.FromNanoseconds(nanoseconds)),
        Stored(StrictType.Text, s_date, static (string text) => LocalDatePattern.Iso.Parse(text).Value),
        Stored(StrictType.Text, s_exact, static (string text) => decimal.Parse(text, CultureInfo.InvariantCulture)),
        Stored(StrictType.Text, static whole => whole.ToString(CultureInfo.InvariantCulture), static (string text) => ulong.Parse(text, CultureInfo.InvariantCulture)),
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
        => Optional(column.DbType)
            .Match(
                Some: static stated => StrictType.TryGet(stated, out StrictType? type) ? Some(type) : None,
                None: () => Typed(column.ValueConverter?.ToProviderExpression.ReturnType ?? column.MemberType))
            .ToFin(Fault.Of(DataReason.Invalid, (Entity: column.EntityDescriptor.ObjectType, Member: column.MemberName, column.DbType, column.MemberType)));

    internal static byte[] Bytes(ReadOnlyMemory<float> vector) => MemoryMarshal.AsBytes(vector.Span).ToArray();

    private static Option<StrictType> Typed(Type stored)
        => (Nullable.GetUnderlyingType(stored) ?? stored) switch {
            { IsEnum: true } => StrictType.Integer,
            var leaf => s_types.TryGetValue(leaf, out StrictType? type) ? Some(type) : None,
        };

    private static Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> Native(StrictType type, params ReadOnlySpan<Type> members)
        => toSeq(members.ToArray()).Map(member => (Member: member, Type: type, Registered: new Func<MappingSchema, MappingSchema>(static schema => schema)));

    private static (Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered) Stored<TValue, TBound, TRead>(StrictType type, Func<TValue, TBound> bind, Func<TRead, TValue> read)
        where TValue : notnull
        => (typeof(TValue), type, schema => fun(() => schema.AddScalarType(typeof(TValue), type.Kind))().Return(() => schema
            .SetConverter(read)
            .SetConverter<TValue, DataParameter>(value => new DataParameter(name: null, bind(value), type.Kind))));

    // --- [STATEMENTS]

    extension(DataConnection db) {
        internal IO<Unit> Executed(string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token)).Map(static _ => unit);
    }

    // --- [LITERALS]

    extension(string text) {
        internal string Quoted(char mark = '"') => $"{mark}{text.Replace(new string(mark, 1), new string(mark, 2), StringComparison.Ordinal)}{mark}";
    }

    internal static Fin<string> Literal(FilterValue value, ColumnDescriptor column)
        => value switch {
            FilterValue.Flag { Value: var flag } => flag ? "1" : "0",
            FilterValue.Integer { Value: var integer } => Whole(integer),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Real => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
            FilterValue.Exact { Value: var exact } => s_exact(exact).Quoted('\''),
            FilterValue.Text { Value: var text } => text.Quoted('\''),
            FilterValue.Uuid { Value: var id } => Blob(s_uuid(id)),
            FilterValue.Timestamp { Value: var instant } => Whole(s_instant(instant)),
            FilterValue.CalendarDate { Value: var date } => s_date(date).Quoted('\''),
            FilterValue.Span { Value: var span } => Whole(s_span(span)),
            FilterValue.Binary { Value: var bytes } => Blob(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => Declared(column).Map(type => type.Kind is DataType.Int64 ? Whole(ordinal) : name.Quoted('\'')),
        };

    private static string Whole(long value) => value.ToString(CultureInfo.InvariantCulture);

    private static string Blob(byte[] bytes) => $"X'{Convert.ToHexString(bytes)}'";
}
