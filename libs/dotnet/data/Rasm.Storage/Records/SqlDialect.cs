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
    private bool Postgres => Provider is PostgreSQLDataProvider;

    public string TablePrefix { get; init; } = "";

    public Option<string> DatabaseSchema { get; init; }

    public bool EmitNotices { get; init; }

    public Func<DataConnection, string, Option<string>, IO<Unit>>? AdmitLease { get; init; }

    public string RowIdColumn => Postgres ? "ctid" : "rowid";

    internal static string Parameter(ISqlBuilder names, string name) => names.ConvertInline(name, ConvertType.NameToQueryParameter);

    internal static string Quote(ISqlBuilder names, string column) => names.ConvertInline(column, ConvertType.NameToQueryField);

    internal IQueryable<T> Unlocked<T>(IQueryable<T> rows) where T : class
        => Postgres ? rows.AsPostgreSQL().ForUpdateSkipLockedHint() : rows;

    internal string Existing(string column) => Postgres ? "DO SELECT" : $"DO UPDATE SET {column} = EXCLUDED.{column}";

    internal Fin<Unit> KeyedStatements(WriteMode mode)
        => Fault.Unless(Provider is PostgreSQLDataProvider or SQLiteDataProvider, StorageReason.Unsupported, (Provider: Provider.GetType(), Mode: mode));

    internal Fin<string> NullSafeEquals(string left, string right)
        => KeyedStatements(WriteMode.Update).Map(_ => Postgres ? $"{left} IS NOT DISTINCT FROM {right}" : $"{left} IS {right}");

    internal Fin<string> RowValuesIn(string columns, string tuples)
        => KeyedStatements(WriteMode.Delete).Map(_ => Postgres ? $"({columns}) IN ({tuples})" : $"({columns}) IN (VALUES {tuples})");

    internal Fin<string> UpdateFromValues(string operation, string table, string columns, string assignments, string values, string join)
        => KeyedStatements(WriteMode.Update).Map(_ => Postgres
            ? $"/* {operation} */ UPDATE {table} AS _t SET {assignments} FROM (VALUES {values}) AS _v({columns}) WHERE {join}"
            : $"/* {operation} */ WITH _v({columns}) AS (VALUES {values}) UPDATE {table} AS _t SET {assignments} FROM _v WHERE {join}");

    internal IO<Unit> AcquireLeaseAdmission(DataConnection db, string queue, Option<string> partition)
        => (AdmitLease, Provider, db.Transaction) switch {
            ( { } admit, _, _) => admit(db, queue, partition),
            (_, PostgreSQLDataProvider, { }) => AdmitPostgresLease(this, db, queue, partition),
            (_, SQLiteDataProvider, { }) => unitIO,
            _ => IO.fail<Unit>(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Queue: queue, Partition: partition))),
        };

    public Fin<string> ToSql<T>(EntityDescriptor entity, Filter<T> filter) where T : class
        => Fault.Unless(Provider is PostgreSQLDataProvider or SQLiteDataProvider, StorageReason.Unsupported, (Provider: Provider.GetType(), Row: typeof(T)))
            .Bind(_ => filter.Fold(
                parts => Logical(parts, " AND ", identityValue: true),
                parts => Logical(parts, " OR ", identityValue: false),
                static inner => inner.Map(static held => $"NOT ({held})"),
                comparison => entity.Described(comparison.Column).Bind(held => Compared(held, comparison)),
                members => entity.Described(members.Column).Bind(held => Membership(held, members)),
                absent => entity.Described(absent.Column).Map(static held => $"{Quoted(held.ColumnName)} IS NULL")));

    private Fin<string> Logical(Seq<Fin<string>> terms, string op, bool identityValue)
        => terms.IsEmpty ? Boolean(identityValue) : terms.Traverse(identity).As().Map(held => $"({string.Join(op, held)})");

    private Fin<string> Membership<T>(ColumnDescriptor column, Filter<T>.In members) where T : class
        => members.Values.IsEmpty
            ? Boolean(value: false)
            : members.Values.Traverse(value => members.Column.Validated(value).Bind(valid => Literal(column, valid))).As()
                .Map(literals => $"{Quoted(column.ColumnName)} IN ({string.Join(", ", literals)})");

    private Fin<string> Compared<T>(ColumnDescriptor column, Filter<T>.Compare comparison) where T : class {
        string name = Quoted(column.ColumnName);
        FilterValue value = comparison.Value;
        return !comparison.Column.Supports(comparison.Op)
            ? Fault.Of(StorageReason.Invalid, (Column: column.MemberName, comparison.Op, Value: value))
            : !Postgres && comparison.Column.Exact && comparison.Op.IsOrdered
                ? Fault.Of(StorageReason.Unsupported, (Column: column.MemberName, comparison.Op, Value: value))
                : comparison.Column.Validated(value).Bind(valid => Literal(column, valid)).Map(literal => (comparison.Op, Postgres) switch {
                    (CompareOp.Eq, _) => $"{name} = {literal}",
                    (CompareOp.Lt, _) => $"{name} < {literal}",
                    (CompareOp.Le, _) => $"{name} <= {literal}",
                    (CompareOp.Gt, _) => $"{name} > {literal}",
                    (CompareOp.Ge, _) => $"{name} >= {literal}",
                    (CompareOp.Contains, true) => $"strpos({name}, {literal}) > 0",
                    (CompareOp.Contains, false) => $"instr({name}, {literal}) > 0",
                    (CompareOp.StartsWith, true) => $"{name} ^@ {literal}",
                    (CompareOp.StartsWith, false) => $"substr({name}, 1, length({literal})) = {literal}",
                    (CompareOp.EndsWith, true) => $"right({name}, length({literal})) = {literal}",
                    (CompareOp.EndsWith, false) => $"substr({name}, length({name}) - length({literal}) + 1) = {literal}",
                });
    }

    private Fin<string> Literal(ColumnDescriptor column, FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => Boolean(flag),
            FilterValue.Integer { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Exact { Value: var exact } => Postgres ? exact.ToString(CultureInfo.InvariantCulture) : $"'{exact.ToString("G29", CultureInfo.InvariantCulture)}'",
            FilterValue.Text { Value: var text } => Text(column, text),
            FilterValue.Uuid { Value: var id } => Postgres ? $"'{id:D}'::uuid" : $"X'{Convert.ToHexString(id.ToByteArray(bigEndian: true))}'",
            FilterValue.Timestamp { Value: var instant } => Postgres
                ? $"timestamptz '{InstantPattern.ExtendedIso.Format(instant)}'"
                : instant.ToUnixTimeTicks().ToString(CultureInfo.InvariantCulture),
            FilterValue.CalendarDate { Value: var date } => $"{(Postgres ? "date " : "")}'{LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso))}'",
            FilterValue.Binary { Value: var bytes } => Binary(Convert.ToHexString(bytes.AsSpan())),
            FilterValue.Choice { Ordinal: var ordinal }
                when !Postgres && StoreSchema.Underlying(column.GetConvertedDbDataType().SystemType) == typeof(ulong)
                => $"'{ordinal.ToString(CultureInfo.InvariantCulture)}'",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => !column.IsText
                && column.GetDbDataType(completeDataType: true).DataType is DataType.SByte or DataType.Byte or DataType.Int16 or DataType.UInt16
                    or DataType.Int32 or DataType.UInt32 or DataType.Int64 or DataType.UInt64
                ? ordinal.ToString(CultureInfo.InvariantCulture)
                : Text(column, name),
            FilterValue.Span { Value: var span } when span.ToInt128Nanoseconds() / (Postgres ? NodaConstants.NanosecondsPerMicrosecond : 1) is var units
                && units >= long.MinValue && units <= long.MaxValue
                => Postgres
                    ? string.Create(CultureInfo.InvariantCulture, $"interval '{(long)units} microseconds'")
                    : ((long)units).ToString(CultureInfo.InvariantCulture),
            FilterValue.Real or FilterValue.Span => Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: value)),
        };

    private string Boolean(bool value) => Postgres ? value ? "true" : "false" : value ? "1" : "0";

    private string Binary(string hex) => Postgres ? $"E'\\\\x{hex}'::bytea" : $"X'{hex}'";

    private static string Quoted(string name) => $"\"{name.Replace("\"", "\"\"", StringComparison.Ordinal)}\"";

    private Fin<string> Text(ColumnDescriptor column, string value)
        => Fault.Unless(!value.Contains('\0', StringComparison.Ordinal), StorageReason.Invalid, (Column: column.MemberName, Value: value))
            .Map(_ => value.Replace("'", "''", StringComparison.Ordinal))
            .Map(text => Postgres && text.Contains('\\', StringComparison.Ordinal) ? $"E'{text.Replace("\\", "\\\\", StringComparison.Ordinal)}'" : $"'{text}'");

    private static IO<Unit> AdmitPostgresLease(SqlDialect dialect, DataConnection db, string queue, Option<string> partition) {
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
}
