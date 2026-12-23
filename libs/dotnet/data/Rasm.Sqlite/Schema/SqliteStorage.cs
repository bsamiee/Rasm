using System.Globalization;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Records;

namespace Rasm.Sqlite.Schema;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum StrictType {
    Int,
    Integer,
    Real,
    Text,
    Blob,
    Any,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteStorage {
    private static readonly Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> s_columns = [
        .. Native(StrictType.Integer, typeof(bool), typeof(sbyte), typeof(byte), typeof(short), typeof(ushort), typeof(int), typeof(uint), typeof(long)),
        .. Native(StrictType.Real, typeof(float), typeof(double)),
        .. Native(StrictType.Text, typeof(string), typeof(char)),
        .. Native(StrictType.Blob, typeof(byte[])),
        Stored(StrictType.Blob, static id => id.ToByteArray(bigEndian: true), static (byte[] bytes) => new Guid(bytes, bigEndian: true)),
        Stored(StrictType.Blob, static bytes => bytes, static (byte[] bytes) => new ReadOnlyMemory<byte>(bytes)),
        Stored(StrictType.Blob, static bytes => bytes.AsMemory(), static (byte[] bytes) => ImmutableCollectionsMarshal.AsImmutableArray(bytes)),
        Stored(StrictType.Blob, Bytes, static (byte[] bytes) => new ReadOnlyMemory<float>(Coordinates(bytes))),
        Stored(StrictType.Blob, static vector => Bytes(vector), static (byte[] bytes) => Coordinates(bytes)),
        Stored(StrictType.Integer, static instant => instant.ToUnixTimeTicks(), static (long ticks) => Instant.FromUnixTimeTicks(ticks)),
        Stored(StrictType.Integer, static span => span.ToInt64Nanoseconds(), static (long nanoseconds) => NodaTime.Duration.FromNanoseconds(nanoseconds)),
        Stored(StrictType.Text, static date => LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso)), static (string text) => LocalDatePattern.Iso.Parse(text).Value),
        Stored(StrictType.Text, static exact => exact.ToString("G29", CultureInfo.InvariantCulture),
            static (string text) => decimal.Parse(text, NumberStyles.Float, CultureInfo.InvariantCulture)),
        Stored(StrictType.Text, static whole => whole.ToString(CultureInfo.InvariantCulture), static (string text) => ulong.Parse(text, CultureInfo.InvariantCulture)),
    ];
    private static readonly FrozenDictionary<string, StrictType> s_sqlTypes = Enum.GetValues<StrictType>()
        .ToFrozenDictionary(static type => type.Sql, StringComparer.OrdinalIgnoreCase);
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
                Some: static stated => s_sqlTypes.TryGetValue(stated, out StrictType type) ? Some(type) : None,
                None: () => Typed(column.ValueConverter?.ToProviderExpression.ReturnType ?? column.MemberType))
            .ToFin(Fault.Of(StorageReason.Invalid, (Entity: column.EntityDescriptor.ObjectType, Member: column.MemberName, column.DbType, column.MemberType)));

    internal static byte[] Bytes(ReadOnlyMemory<float> vector) => MemoryMarshal.AsBytes(vector.Span).ToArray();

    private static float[] Coordinates(byte[] bytes)
        => bytes.Length % sizeof(float) is 0
            ? MemoryMarshal.Cast<byte, float>(bytes).ToArray()
            : throw new FormatException($"Invalid vector byte length {bytes.Length}");

    private static Option<StrictType> Typed(Type stored)
        => (Nullable.GetUnderlyingType(stored) ?? stored) switch {
            { IsEnum: true } choice => Typed(choice.GetEnumUnderlyingType()),
            var leaf => s_types.TryGetValue(leaf, out StrictType type) ? Some(type) : None,
        };

    private static Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> Native(StrictType type, params ReadOnlySpan<Type> members)
        => toSeq(members.ToArray()).Map(member => (Member: member, Type: type, Registered: new Func<MappingSchema, MappingSchema>(static schema => schema)));

    private static (Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered) Stored<TValue, TBound, TRead>(StrictType type, Func<TValue, TBound> bind,
        Func<TRead, TValue> read) where TValue : notnull => (typeof(TValue), type, schema => schema.Stored(new SqlDataType(type.StorageType, typeof(TValue)), bind, read));

    extension(StrictType type) {
        internal string Sql => type.ToString().ToUpperInvariant();

        private DataType StorageType => type switch {
            StrictType.Int or StrictType.Integer => DataType.Int64,
            StrictType.Real => DataType.Double,
            StrictType.Text => DataType.NVarChar,
            StrictType.Blob => DataType.VarBinary,
            StrictType.Any => DataType.Undefined,
        };
    }

    extension(DataConnection db) {
        internal IO<Unit> Executed(string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token)).Map(static _ => unit);
    }

    extension(string text) {
        internal string IdentifierKey()
            => text.Any(char.IsAsciiLetterUpper) ? string.Create(text.Length, text, static (target, source) => {
                for (int index = 0; index < source.Length; index++) {
                    char letter = source[index];
                    target[index] = char.IsAsciiLetterUpper(letter) ? char.ToLowerInvariant(letter) : letter;
                }
            }) : text;

        internal string Quoted(char mark = '"') => $"{mark}{text.Replace(new string(mark, 1), new string(mark, 2), StringComparison.Ordinal)}{mark}";
    }
}
