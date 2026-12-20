using System.Buffers.Binary;
using System.Globalization;
using System.IO.Hashing;
using System.Text;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.SQLite;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;

namespace Rasm.Storage.Records;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqlDialect(IDataProvider Provider, Func<Error, Error> MapFault) {
    private static readonly DialectProfile s_postgres = new(
        RowIdColumn: "ctid",
        TextualExact: false,
        UsesRowLockHint: true,
        ExistingClause: static _ => "DO SELECT",
        NullSafeEqualsClause: static (left, right) => $"{left} IS NOT DISTINCT FROM {right}",
        RowValuesInClause: static (columns, tuples) => $"({columns}) IN ({tuples})",
        UpdateFromValuesSql: static (operation, table, columns, assignments, values, join)
            => $"/* {operation} */ UPDATE {table} AS _t SET {assignments} FROM (VALUES {values}) AS _v({columns}) WHERE {join}",
        BooleanLiteral: static value => value ? "true" : "false",
        TextLiteral: static text => text.Contains('\\', StringComparison.Ordinal)
            ? $"E'{text.Replace("\\", "\\\\", StringComparison.Ordinal)}'"
            : $"'{text}'",
        ExactLiteral: static exact => exact.ToString(CultureInfo.InvariantCulture),
        UuidLiteral: static id => $"'{id:D}'::uuid",
        TimestampLiteral: static instant => $"timestamptz '{InstantPattern.ExtendedIso.Format(instant)}'",
        DateLiteral: static date => $"date '{LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso))}'",
        BinaryLiteral: static bytes => $"E'\\\\x{Convert.ToHexString(bytes)}'::bytea",
        UlongEnumLiteral: static ordinal => ordinal.ToString(CultureInfo.InvariantCulture),
        SpanScale: 1_000,
        SpanLiteral: static units => string.Create(CultureInfo.InvariantCulture, $"interval '{units} microseconds'"),
        ContainsClause: static (name, literal) => $"strpos({name}, {literal}) > 0",
        StartsWithClause: static (name, literal) => $"{name} ^@ {literal}",
        EndsWithClause: static (name, literal) => $"right({name}, length({literal})) = {literal}",
        AdmitLeaseLock: AdmitPostgresLease);

    private static readonly DialectProfile s_sqlite = new(
        RowIdColumn: "rowid",
        TextualExact: true,
        UsesRowLockHint: false,
        ExistingClause: static column => $"DO UPDATE SET {column} = EXCLUDED.{column}",
        NullSafeEqualsClause: static (left, right) => $"{left} IS {right}",
        RowValuesInClause: static (columns, tuples) => $"({columns}) IN (VALUES {tuples})",
        UpdateFromValuesSql: static (operation, table, columns, assignments, values, join)
            => $"/* {operation} */ WITH _v({columns}) AS (VALUES {values}) UPDATE {table} AS _t SET {assignments} FROM _v WHERE {join}",
        BooleanLiteral: static value => value ? "1" : "0",
        TextLiteral: static text => $"'{text}'",
        ExactLiteral: static exact => $"'{exact.ToString("G29", CultureInfo.InvariantCulture)}'",
        UuidLiteral: static id => $"X'{Convert.ToHexString(id.ToByteArray(bigEndian: true))}'",
        TimestampLiteral: static instant => instant.ToUnixTimeTicks().ToString(CultureInfo.InvariantCulture),
        DateLiteral: static date => $"'{LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso))}'",
        BinaryLiteral: static bytes => $"X'{Convert.ToHexString(bytes)}'",
        UlongEnumLiteral: static ordinal => $"'{ordinal.ToString(CultureInfo.InvariantCulture)}'",
        SpanScale: 1,
        SpanLiteral: static units => units.ToString(CultureInfo.InvariantCulture),
        ContainsClause: static (name, literal) => $"instr({name}, {literal}) > 0",
        StartsWithClause: static (name, literal) => $"substr({name}, 1, length({literal})) = {literal}",
        EndsWithClause: static (name, literal) => $"substr({name}, length({name}) - length({literal}) + 1) = {literal}",
        AdmitLeaseLock: static (dialect, db, queue, partition) => db.Transaction is not null
            ? unitIO
            : IO.fail<Unit>(Fault.Of(StorageReason.Unsupported, (Provider: dialect.Provider.GetType(), Queue: queue, Partition: partition))));

    private Option<DialectProfile> Profile
        => Provider switch {
            PostgreSQLDataProvider => s_postgres,
            SQLiteDataProvider => s_sqlite,
            _ => None,
        };

    public string TablePrefix { get; init; } = "";

    public Option<string> DatabaseSchema { get; init; }

    public bool EmitNotices { get; init; }

    public Func<DataConnection, string, Option<string>, IO<Unit>>? AdmitLease { get; init; }

    public string RowIdColumn => Profile.Map(static profile => profile.RowIdColumn).IfNone("rowid");

    internal static string Parameter(ISqlBuilder names, string name) => names.ConvertInline(name, ConvertType.NameToQueryParameter);

    internal static string Quote(ISqlBuilder names, string column) => names.ConvertInline(column, ConvertType.NameToQueryField);

    internal IQueryable<T> Unlocked<T>(IQueryable<T> rows) where T : class
        => Profile.Exists(static profile => profile.UsesRowLockHint) ? rows.AsPostgreSQL().ForUpdateSkipLockedHint() : rows;

    internal string Existing(string column)
        => Profile.Match(
            Some: profile => profile.ExistingClause(column),
            None: () => $"DO UPDATE SET {column} = EXCLUDED.{column}");

    internal Fin<string> NullSafeEquals(string left, string right)
        => Profile
            .ToFin(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Operation: nameof(NullSafeEquals))))
            .Map(profile => profile.NullSafeEqualsClause(left, right));

    internal Fin<string> RowValuesIn(string columns, string tuples)
        => Profile
            .ToFin(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Operation: nameof(RowValuesIn))))
            .Map(profile => profile.RowValuesInClause(columns, tuples));

    internal Fin<string> UpdateFromValues(string operation, string table, string columns, string assignments, string values, string join)
        => Profile
            .ToFin(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Operation: nameof(UpdateFromValues))))
            .Map(profile => profile.UpdateFromValuesSql(operation, table, columns, assignments, values, join));

    internal IO<Unit> AcquireLeaseAdmission(DataConnection db, string queue, Option<string> partition)
        => AdmitLease is { } custom
            ? custom(db, queue, partition)
            : Profile.Match(
                Some: profile => profile.AdmitLeaseLock(this, db, queue, partition),
                None: () => IO.fail<Unit>(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Queue: queue, Partition: partition))));

    public Fin<string> ToSql<T>(EntityDescriptor entity, Filter<T> filter) where T : class
        => Profile
            .ToFin(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Row: typeof(T))))
            .Bind(profile => filter.Fold(
                parts => parts.IsEmpty ? profile.BooleanLiteral(arg: true) : parts.Traverse(identity).As().Map(static held => $"({string.Join(" AND ", held)})"),
                parts => parts.IsEmpty ? profile.BooleanLiteral(arg: false) : parts.Traverse(identity).As().Map(static held => $"({string.Join(" OR ", held)})"),
                static inner => inner.Map(static held => $"NOT ({held})"),
                comparison => entity.Described(comparison.Column.MemberName).Bind(held => Compared(profile, held, comparison)),
                members => entity.Described(members.Column.MemberName).Bind(held => Membership(profile, held, members.Values)),
                absent => entity.Described(absent.Column.MemberName).Map(static held => $"{Quoted(held.ColumnName)} IS NULL")));

    private static Fin<string> Membership(DialectProfile profile, ColumnDescriptor column, Seq<FilterValue> values)
        => values.IsEmpty
            ? profile.BooleanLiteral(arg: false)
            : values.Traverse(value => Literal(profile, column, value)).As().Map(literals => $"{Quoted(column.ColumnName)} IN ({string.Join(", ", literals)})");

    private static Fin<string> Compared<T>(DialectProfile profile, ColumnDescriptor column, Filter<T>.Compare comparison) where T : class {
        string name = Quoted(column.ColumnName);
        FilterValue value = comparison.Value;
        return !value.Supports(comparison.Op) || (comparison.Op.IsTextual && comparison.Column.Unwrapped != typeof(string))
            ? Fault.Of(StorageReason.Invalid, (Column: column.MemberName, comparison.Op, Value: value))
            : profile.TextualExact && comparison.Column.Exact(value) && comparison.Op.IsOrdered
                ? Fault.Of(StorageReason.Unsupported, (Column: column.MemberName, comparison.Op, Value: value))
                : Literal(profile, column, value).Map(literal => comparison.Op switch {
                    CompareOp.Eq => $"{name} = {literal}",
                    CompareOp.Lt => $"{name} < {literal}",
                    CompareOp.Le => $"{name} <= {literal}",
                    CompareOp.Gt => $"{name} > {literal}",
                    CompareOp.Ge => $"{name} >= {literal}",
                    CompareOp.Contains => profile.ContainsClause(name, literal),
                    CompareOp.StartsWith => profile.StartsWithClause(name, literal),
                    CompareOp.EndsWith => profile.EndsWithClause(name, literal),
                });
    }

    private static Fin<string> Literal(DialectProfile profile, ColumnDescriptor column, FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => profile.BooleanLiteral(flag),
            FilterValue.Integer { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Real => Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: value)),
            FilterValue.Exact { Value: var exact } => profile.ExactLiteral(exact),
            FilterValue.Text { Value: var text } => Text(profile, column, text),
            FilterValue.Uuid { Value: var id } => profile.UuidLiteral(id),
            FilterValue.Timestamp { Value: var instant } => profile.TimestampLiteral(instant),
            FilterValue.CalendarDate { Value: var date } => profile.DateLiteral(date),
            FilterValue.Binary { Value: var bytes } => profile.BinaryLiteral(bytes.IsDefault ? [] : bytes.AsSpan()),
            FilterValue.Choice { Ordinal: var ordinal }
                when profile.TextualExact && StoreSchema.Underlying(column.GetConvertedDbDataType().SystemType) == typeof(ulong)
                => profile.UlongEnumLiteral(ordinal),
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => !column.IsText
                && column.GetDbDataType(completeDataType: true).DataType is DataType.SByte or DataType.Byte or DataType.Int16 or DataType.UInt16
                    or DataType.Int32 or DataType.UInt32 or DataType.Int64 or DataType.UInt64
                ? ordinal.ToString(CultureInfo.InvariantCulture)
                : Text(profile, column, name),
            FilterValue.Span { Value: var span } when span.ToInt128Nanoseconds() / profile.SpanScale is var units && units >= long.MinValue && units <= long.MaxValue
                => profile.SpanLiteral((long)units),
            FilterValue.Span => Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: value)),
        };

    private static string Quoted(string name) => $"\"{name.Replace("\"", "\"\"", StringComparison.Ordinal)}\"";

    private static Fin<string> Text(DialectProfile profile, ColumnDescriptor column, string value)
        => Fault.Unless(!value.Contains('\0', StringComparison.Ordinal), StorageReason.Invalid, (Column: column.MemberName, Value: value))
            .Map(_ => value.Replace("'", "''", StringComparison.Ordinal))
            .Map(profile.TextLiteral);

    private static IO<Unit> AdmitPostgresLease(SqlDialect dialect, DataConnection db, string queue, Option<string> partition) {
        if (db.Transaction is null)
            return IO.fail<Unit>(Fault.Of(StorageReason.Unsupported, (Provider: dialect.Provider.GetType(), Queue: queue, Partition: partition)));

        ISqlBuilder names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        long queueKey = LockKey(dialect.DatabaseSchema, dialect.TablePrefix, queue, None);
        return partition.Match(
            Some: value => {
                long raw = LockKey(dialect.DatabaseSchema, dialect.TablePrefix, queue, Some(value));
                long partitionKey = raw == queueKey ? raw ^ 1L : raw;
                string sql = $"SELECT pg_advisory_xact_lock_shared({Parameter(names, "q")}), pg_advisory_xact_lock({Parameter(names, "p")})";
                DataParameter[] parameters = [new("q", queueKey, DataType.Int64), new("p", partitionKey, DataType.Int64)];
                return IO.liftAsync(env => db.ExecuteAsync(sql, env.Token, parameters)).Map(static _ => unit);
            },
            None: () => {
                string sql = $"SELECT pg_advisory_xact_lock({Parameter(names, "q")})";
                DataParameter[] parameters = [new("q", queueKey, DataType.Int64)];
                return IO.liftAsync(env => db.ExecuteAsync(sql, env.Token, parameters)).Map(static _ => unit);
            });
    }

    private static long LockKey(Option<string> schema, string prefix, string queue, Option<string> partition) {
        XxHash64 hasher = new();
        AppendPart(hasher, schema.Match(Some: static value => $"s:{value}", None: static () => "n"));
        AppendPart(hasher, prefix);
        AppendPart(hasher, queue);
        AppendPart(hasher, partition.Match(Some: static value => $"p:{value}", None: static () => "q"));
        return unchecked((long)hasher.GetCurrentHashAsUInt64());
    }

    private static void AppendPart(XxHash64 hasher, string value) {
        Span<byte> length = stackalloc byte[sizeof(int)];
        byte[] bytes = Encoding.UTF8.GetBytes(value);
        BinaryPrimitives.WriteInt32LittleEndian(length, bytes.Length);
        hasher.Append(length);
        hasher.Append(bytes);
    }

    private sealed record DialectProfile(
        string RowIdColumn,
        bool TextualExact,
        bool UsesRowLockHint,
        Func<string, string> ExistingClause,
        Func<string, string, string> NullSafeEqualsClause,
        Func<string, string, string> RowValuesInClause,
        Func<string, string, string, string, string, string, string> UpdateFromValuesSql,
        Func<bool, string> BooleanLiteral,
        Func<string, string> TextLiteral,
        Func<decimal, string> ExactLiteral,
        Func<Guid, string> UuidLiteral,
        Func<Instant, string> TimestampLiteral,
        Func<LocalDate, string> DateLiteral,
        Func<ReadOnlySpan<byte>, string> BinaryLiteral,
        Func<decimal, string> UlongEnumLiteral,
        int SpanScale,
        Func<long, string> SpanLiteral,
        Func<string, string, string> ContainsClause,
        Func<string, string, string> StartsWithClause,
        Func<string, string, string> EndsWithClause,
        Func<SqlDialect, DataConnection, string, Option<string>, IO<Unit>> AdmitLeaseLock);
}
