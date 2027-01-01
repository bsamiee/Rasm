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
using SuperLinq;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SqlDialect(IDataProvider Provider, Func<Error, Error> MapFault) {
    public string TablePrefix { get; init; } = "";
    public Option<string> DatabaseSchema { get; init; }
    public bool EmitNotices { get; init; }
    public Func<DataConnection, string, Option<string>, IO<Unit>>? AdmitLease { get; init; }

    private bool Postgres => Provider is PostgreSQLDataProvider;
    public string RowIdColumn => Postgres ? "ctid" : "rowid";

    // --- [FRAGMENTS]

    internal static string Parameter(ISqlBuilder names, string name) => names.ConvertInline(name, ConvertType.NameToQueryParameter);
    internal static string Quote(ISqlBuilder names, string column) => names.ConvertInline(column, ConvertType.NameToQueryField);

    public static string OnDelete(DeleteAction action)
        => action switch {
            DeleteAction.NoAction => "NO ACTION",
            DeleteAction.Restrict => "RESTRICT",
            DeleteAction.Cascade => "CASCADE",
            DeleteAction.SetNull => "SET NULL",
        };

    internal IQueryable<T> Unlocked<T>(IQueryable<T> rows) where T : class
        => Postgres ? rows.AsPostgreSQL().ForUpdateSkipLockedHint() : rows;

    public string Folded(string operand)
        => Postgres
            ? $"translate({operand}, '{SearchIndex.Folding.From}', '{SearchIndex.Folding.To}')"
            : SearchIndex.Folding.From.ZipLongest(SearchIndex.Folding.To.Select(static letter => letter.ToString()), static (from, to) => (From: from, To: to))
                .Aggregate(operand, static (text, letter) => $"replace({text}, '{letter.From}', '{letter.To}')");

    internal string Existing(string column) => Postgres ? "DO SELECT" : $"DO UPDATE SET {column} = EXCLUDED.{column}";

    internal Fin<Unit> KeyedStatements(WriteMode mode)
        => Fault.Unless(Provider is PostgreSQLDataProvider or SQLiteDataProvider, StorageReason.Unsupported, (Provider: Provider.GetType(), Mode: mode));

    internal string NullSafeEquals(string left, string right)
        => Postgres ? $"{left} IS NOT DISTINCT FROM {right}" : $"{left} IS {right}";

    internal string RowValuesIn(string columns, string tuples)
        => Postgres ? $"({columns}) IN ({tuples})" : $"({columns}) IN (VALUES {tuples})";

    internal string UpdateFromValues(string operation, string table, string columns, string assignments, string values, string join)
        => Postgres
            ? $"/* {operation} */ UPDATE {table} AS _t SET {assignments} FROM (VALUES {values}) AS _v({columns}) WHERE {join}"
            : $"/* {operation} */ WITH _v({columns}) AS (VALUES {values}) UPDATE {table} AS _t SET {assignments} FROM _v WHERE {join}";

    // --- [FILTERS]

    public Fin<string> ToSql<T>(MappingSchema mapping, DataOptions options, Filter<T> filter) where T : class
        => Fault.Unless(Provider is PostgreSQLDataProvider or SQLiteDataProvider, StorageReason.Unsupported, (Provider: Provider.GetType(), Row: typeof(T)))
            .Bind(_ => {
                ISqlBuilder names = Provider.CreateSqlBuilder(mapping, options);
                return filter.Bind(
                    mapping,
                    parts => Logical(parts, " AND ", identityValue: true),
                    parts => Logical(parts, " OR ", identityValue: false),
                    static inner => inner.Map(static held => $"({held}) IS NOT TRUE"),
                    (reference, column, op, value) => Literal(reference, column, value, mapping, options)
                        .Map(literal => Compared(Quote(names, column.ColumnName), op, literal)),
                    (reference, column, values) => values.IsEmpty
                        ? Boolean(value: false)
                        : values.Traverse(value => Literal(reference, column, value, mapping, options)).As()
                            .Map(literals => $"{Quote(names, column.ColumnName)} IN ({string.Join(", ", literals)})"),
                    (_, column) => $"{Quote(names, column.ColumnName)} IS NULL");
            });

    private Fin<string> Logical(Seq<Fin<string>> terms, string op, bool identityValue)
        => terms.IsEmpty ? Boolean(identityValue) : terms.Traverse(identity).As().Map(held => $"({string.Join(op, held)})");

    private string Compared(string name, CompareOp op, string literal)
        => (op, Postgres) switch {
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
        };

    private Fin<string> Literal<T>(ColumnRef<T> reference, ColumnDescriptor column, FilterValue value, MappingSchema mapping, DataOptions options) where T : class
        => reference.ProviderValue(column, value, mapping).Bind(stored => stored.Value switch {
            string text => Text(column, text),
            _ when reference.IsTextualExact(column, mapping) => Literal(column, value),
            _ => Try.lift(() => {
                StringBuilder sql = new();
                return mapping.ValueToSqlConverter.TryConvert(sql, mapping, stored.Type, options, stored.Value)
                    ? Some(sql.ToString())
                    : Option<string>.None;
            }).Run().Bind(rendered => rendered.Match(Some: static text => text, None: () => Literal(column, value))),
        });

    private Fin<string> Literal(ColumnDescriptor column, FilterValue value)
        => value switch {
            bool flag => Boolean(flag),
            long number => number.ToString(CultureInfo.InvariantCulture),
            double real when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            decimal exact => Postgres ? exact.ToString(CultureInfo.InvariantCulture) : $"'{exact.ToString("G29", CultureInfo.InvariantCulture)}'",
            string text => Text(column, text),
            Guid id => Postgres ? $"'{id:D}'::uuid" : $"X'{Convert.ToHexString(id.ToByteArray(bigEndian: true))}'",
            Instant instant => Postgres
                ? $"timestamptz '{InstantPattern.ExtendedIso.Format(instant)}'"
                : instant.ToUnixTimeTicks().ToString(CultureInfo.InvariantCulture),
            LocalDate date => $"{(Postgres ? "date " : "")}'{LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso))}'",
            FilterValue.Binary { Value: var bytes } => Binary(Convert.ToHexString(bytes.AsSpan())),
            FilterValue.Choice { Ordinal: var ordinal }
                when !Postgres && StoreSchema.Underlying(column.GetConvertedDbDataType().SystemType) == typeof(ulong)
                => $"'{ordinal.ToString(CultureInfo.InvariantCulture)}'",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => !column.IsText
                && column.GetDbDataType(completeDataType: true).DataType is DataType.SByte or DataType.Byte or DataType.Int16 or DataType.UInt16
                    or DataType.Int32 or DataType.UInt32 or DataType.Int64 or DataType.UInt64
                ? ordinal.ToString(CultureInfo.InvariantCulture)
                : Text(column, name),
            NodaTime.Duration span when span.ToInt128Nanoseconds() / (Postgres ? NodaConstants.NanosecondsPerMicrosecond : 1) is var units
                && units >= long.MinValue && units <= long.MaxValue
                => Postgres
                    ? string.Create(CultureInfo.InvariantCulture, $"interval '{(long)units} microseconds'")
                    : ((long)units).ToString(CultureInfo.InvariantCulture),
            double or NodaTime.Duration => Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: value)),
        };

    private string Boolean(bool value) => Postgres ? value ? "true" : "false" : value ? "1" : "0";
    private string Binary(string hex) => Postgres ? $"E'\\\\x{hex}'::bytea" : $"X'{hex}'";

    private Fin<string> Text(ColumnDescriptor column, string value)
        => Fault.Unless(!value.Contains('\0', StringComparison.Ordinal), StorageReason.Invalid, (Column: column.MemberName, Value: value))
            .Map(_ => value.Replace("'", "''", StringComparison.Ordinal))
            .Map(text => Postgres && text.Contains('\\', StringComparison.Ordinal) ? $"E'{text.Replace("\\", "\\\\", StringComparison.Ordinal)}'" : $"'{text}'");

    // --- [LOCKS]

    internal IO<Unit> AcquireLeaseAdmission(DataConnection db, string queue, Option<string> partition)
        => (AdmitLease, Provider, db.Transaction) switch {
            ( { } admit, _, _) => admit(db, queue, partition),
            (_, PostgreSQLDataProvider, { }) => AdmitPostgresLease(this, db, queue, partition),
            (_, SQLiteDataProvider, { }) => unitIO,
            _ => IO.fail<Unit>(Fault.Of(StorageReason.Unsupported, (Provider: Provider.GetType(), Queue: queue, Partition: partition))),
        };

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
