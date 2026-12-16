using System.Globalization;
using System.Text.RegularExpressions;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.Copy;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

public enum OptimizeMode {
    Merge,
    Final,
}

public enum ColumnCodec {
    DoubleDelta,
    Gorilla,
    Delta,
    Zstd,
    Lz4,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record MergeEngine<T> where T : class {
    public sealed record MergeTree : MergeEngine<T>;

    public sealed record Aggregating : MergeEngine<T>;

    public sealed record Summing(Seq<ColumnRef<T>> Columns) : MergeEngine<T>;

    public sealed record Replacing(Option<ColumnRef<T>> Version = default, Option<ColumnRef<T>> IsDeleted = default) : MergeEngine<T>;
}

public sealed record TableStorage<T>(MergeEngine<T> Engine, Seq<ColumnRef<T>> OrderBy, Option<ColumnRef<T>> PartitionBy = default,
    Option<(ColumnRef<T> Timestamp, NodaTime.Duration After)> Ttl = default, Seq<(ColumnRef<T> Column, ColumnCodec Codec)> Codecs = default) where T : class {
    internal Fin<TableLayout> Layout(MappingSchema mapping)
        => (Engine switch {
            MergeEngine<T>.MergeTree => Fin.Succ("MergeTree"),
            MergeEngine<T>.Aggregating => Fin.Succ("AggregatingMergeTree"),
            MergeEngine<T>.Summing { Columns.IsEmpty: true } => Fin.Succ("SummingMergeTree"),
            MergeEngine<T>.Summing { Columns: var columns } => Named(mapping, columns)
                .Map(static names => $"SummingMergeTree(({string.Join(", ", names.Map(ClickHouseInterpreter.Quote))}))"),
            MergeEngine<T>.Replacing { Version.IsNone: true, IsDeleted.IsNone: true } => Fin.Succ("ReplacingMergeTree"),
            MergeEngine<T>.Replacing { Version: var version, IsDeleted: var deleted } => Named(mapping, version.ToSeq() + deleted.ToSeq())
                .Map(static names => $"ReplacingMergeTree({string.Join(", ", names.Map(ClickHouseInterpreter.Quote))})"),
        },
                Named(mapping, OrderBy),
                Named(mapping, PartitionBy.ToSeq()),
                Named(mapping, Ttl.Map(static held => held.Timestamp).ToSeq()),
                Named(mapping, Codecs.Map(static held => held.Column)))
            .Apply((engine, order, partition, expiring, coded) => new TableLayout(
                engine,
                order,
                partition.Head,
                expiring.Head.Bind(column => Ttl.Map(held => (column, held.After))),
                toHashMap(coded.Zip(Codecs.Map(static held => held.Codec)))))
            .As();

    private static Fin<Seq<string>> Named(MappingSchema mapping, Seq<ColumnRef<T>> columns)
        => columns
            .Traverse(column => Optional(mapping.GetEntityDescriptor(typeof(T))[column.MemberName])
                .Map(static held => held.ColumnName)
                .ToFin(Fault.Of(DataReason.Invalid, (Row: typeof(T), Column: column.MemberName))))
            .As();
}

internal sealed record TableLayout(string Engine, Seq<string> OrderBy, Option<string> PartitionBy, Option<(string Column, NodaTime.Duration After)> Ttl,
    HashMap<string, ColumnCodec> Codecs);

public sealed record ClickHouseAddress(string Connection, Option<StoreSchema> Schema = default) : StoreAddress {
    internal HashMap<Type, Func<MappingSchema, Fin<TableLayout>>> Layouts { get; init; }

    internal MappingSchema Mapping => Schema.IfNone(StoreSchema.Empty).Mapping;

    public ClickHouseAddress WithTable<T>(TableStorage<T> storage) where T : class => this with { Layouts = Layouts.AddOrUpdate(typeof(T), storage.Layout) };

    public static Op<Unit> Optimize<T>(OptimizeMode mode) where T : class => new TableOptimize<T>(mode);

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => toSeq(Layouts).Traverse(table => table.Value(Mapping).Map(layout => (table.Key, layout))).As())
            .Bind(layouts => IO.lift(() => new ClickHouseDataSource(Connection)).Map(StoreInterpreter (source) => new ClickHouseInterpreter(
                now,
                this,
                source,
                new DataOptions()
                    .UseConnectionFactory(ClickHouseTools.GetDataProvider(ClickHouseProvider.ClickHouseDriver), _ => source.CreateConnection())
                    .UseMappingSchema(Mapping),
                toHashMap(layouts),
                None)));
}

internal sealed record TableOptimize<T>(OptimizeMode Mode) : Op<Unit> where T : class {
    protected override bool IsIdempotent => true;

    protected override Fin<IO<IO<Unit>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => (target, scope.IsNone) switch {
            (ClickHouseInterpreter clickHouse, true) => clickHouse.Ran(typeof(T), connection => IO
                .liftAsync(env => connection.ExecuteAsync(
                    Mode switch {
                        OptimizeMode.Merge => $"OPTIMIZE TABLE {ClickHouseInterpreter.Quote(connection.MappingSchema.GetEntityDescriptor(typeof(T)).TableName)}",
                        OptimizeMode.Final => $"OPTIMIZE TABLE {ClickHouseInterpreter.Quote(connection.MappingSchema.GetEntityDescriptor(typeof(T)).TableName)} FINAL",
                    },
                    env.Token))
                .Map(static _ => unit)),
            (ClickHouseInterpreter, false) => Fault.Of(DataReason.Unsupported, (Leaf: GetType(), Scope: scope)),
            _ => Fault.Of(DataReason.Unsupported, this),
        };
}

[Table("tables", Database = "system")]
internal sealed record SystemTable(
    [property: Column("database")] string Database,
    [property: Column("name")] string Name,
    [property: Column("engine_full")] string EngineFull,
    [property: Column("sorting_key")] string SortingKey,
    [property: Column("partition_key")] string PartitionKey);

[Table("columns", Database = "system")]
internal sealed record SystemColumn(
    [property: Column("database")] string Database,
    [property: Column("table")] string Table,
    [property: Column("name")] string Name,
    [property: Column("type")] string Type,
    [property: Column("compression_codec")] string CompressionCodec);

internal abstract record PendingRows {
    internal abstract IO<long> Copy(DataConnection connection);
}

internal sealed record PendingRows<T>(Seq<T> Rows) : PendingRows where T : class {
    internal override IO<long> Copy(DataConnection connection) => IO.liftAsync(env => connection.BulkCopyAsync(Rows, env.Token)).Map(static copied => copied.RowsCopied);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseAddress address, ClickHouseDataSource source, DataOptions rows, HashMap<Type, TableLayout> layouts,
    Option<(DataConnection Rows, Atom<HashMap<Type, PendingRows>> Pending)> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected override MappingSchema Mapping => address.Mapping;

    public override ValueTask DisposeAsync()
        => new(IO.liftVAsync(() => source.DisposeAsync().ToUnit()).Bind(_ => IO.liftVAsync(() => base.DisposeAsync().ToUnit())).RunAsync().AsTask());

    internal static string Quote(string name) => $"`{name.Replace("`", "``", StringComparison.Ordinal)}`";

    internal IO<IO<T>> Ran<T>(object subject, Func<DataConnection, IO<T>> run)
        => useAsync(IO.lift(() => new DataConnection(rows))).Bind(run).Bracket().MapFail(Faulted(subject)).Map(static value => IO.pure(value));

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.Batch => unit,
            Scope.ReadTransaction or Scope.WriteTransaction => base.Accepts(scope),
        };

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => (from connection in useAsync(IO.lift(() => new DataConnection(rows)))
                            from pending in IO.lift(static () => Atom(HashMap<Type, PendingRows>()))
                            from read in IO.lift(() => plan(new ClickHouseInterpreter(Now, address, source, rows, layouts, Some((connection, pending))))).Flatten()
                            from flushed in toSeq(pending.Value.Values).MapM(held => held.Copy(connection)).MapFail(Faulted(GetType()))
                            from value in read
                            select value).Bracket(),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope))),
        };

    // --- [ROWS]

    protected override Fin<IO<DataConnection>> Connection(Option<Scope> scope)
        => batch.Match(Some: static held => IO.pure(held.Rows), None: () => IO.lift(() => new DataConnection(rows)));

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => batch.Match(
                Some: held => held.Pending
                    .SwapIO(pending => pending.AddOrUpdate(
                        typeof(TRow),
                        existing => existing is PendingRows<TRow> typed ? typed with { Rows = typed.Rows + rows } : existing,
                        new PendingRows<TRow>(rows)))
                    .Map(_ => IO.pure((long)rows.Count)),
                None: () => Ran(typeof(TRow), new PendingRows<TRow>(rows).Copy)),
            WriteMode.Update or WriteMode.Upsert or WriteMode.Delete or WriteMode.Merge => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Row: typeof(TRow), Mode: mode)),
        };

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Row: typeof(TRow), Hook: nameof(UpdateRows)));

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Row: typeof(TRow), Hook: nameof(DeleteRows)));

    // --- [SCHEMA]

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => Ran(GetType(), connection =>
            from tables in IO.liftAsync(env => connection.GetTable<SystemTable>().Where(static table => table.Database == Sql.Expr<string>("currentDatabase()")).ToArrayAsync(env.Token))
            from columns in IO.liftAsync(env => connection.GetTable<SystemColumn>().Where(static column => column.Database == Sql.Expr<string>("currentDatabase()")).ToArrayAsync(env.Token))
            let steps = address.Schema
                .ToSeq()
                .Bind(schema => schema.Entities(new TableDiff(Mapping, layouts, toSeq(tables), toSeq(columns))).Bind(static entity => entity)
                    + schema.RetiredTables.Filter(name => tables.Any(table => table.Name == name)).Map(SchemaStep (name) => new SchemaStep.Alter(name, $"DROP TABLE {Quote(name)}")))
                .Map(step => step is SchemaStep.Rebuild { ObjectName: var name } && mode is not SchemaMode.ApplyAllowRebuild ? new SchemaStep.Hazard(name, nameof(SchemaStep.Rebuild)) : step)
            from applied in when(mode is not SchemaMode.PlanOnly && !steps.Exists(static step => step is SchemaStep.Hazard), steps
                    .Bind(static step => step switch {
                        SchemaStep.Create { Sql: var statement } => Seq(statement),
                        SchemaStep.Alter { Sql: var statement } => Seq(statement),
                        SchemaStep.Rebuild { Sql: var statements } => statements,
                        SchemaStep.Hazard => [],
                    })
                    .MapM(statement => IO.liftAsync(env => connection.ExecuteAsync(statement, env.Token)))
                    .Map(static _ => unit))
                .As()
            select steps);

    // --- [FAULTS]

    private static readonly HashMap<int, DataReason> s_codes = HashMap(
        (60, DataReason.SchemaBlocked), (16, DataReason.SchemaBlocked), (81, DataReason.SchemaBlocked),
        (497, DataReason.AccessDenied), (516, DataReason.AccessDenied),
        (202, DataReason.Throttled), (252, DataReason.Throttled),
        (241, DataReason.Unavailable), (159, DataReason.Unavailable),
        (57, DataReason.Taken));

    private static Func<Error, Error> Faulted(object subject)
        => error => error.Exception
            .Bind(static thrown => thrown switch {
                ClickHouseServerException { ErrorCode: var code } => Some((Reason: s_codes.Find(code).IfNone(DataReason.Invalid), Row: Option<int>.None)),
                ClickHouseBulkCopySerializationException { RowIndex: var row } => Some((Reason: DataReason.Invalid, Row: Some(row))),
                HttpRequestException or TimeoutException => Some((Reason: DataReason.Unavailable, Row: Option<int>.None)),
                LinqToDBException => Some((Reason: DataReason.Invalid, Row: Option<int>.None)),
                _ => None,
            })
            .Map(Error (held) => Fault.Of(held.Reason, subject, held.Row, error))
            .IfNone(error);
}

internal sealed partial class TableDiff(MappingSchema mapping, HashMap<Type, TableLayout> layouts, Seq<SystemTable> tables, Seq<SystemColumn> columns)
    : EntityReader<Seq<SchemaStep>> {

    // --- [COLUMNS]

    private const string Timestamp = "DateTime64(6, 'UTC')";

    private static readonly HashMap<DataType, string> s_types = HashMap(
        (DataType.Boolean, "Bool"), (DataType.SByte, "Int8"), (DataType.Byte, "UInt8"), (DataType.Int16, "Int16"), (DataType.UInt16, "UInt16"),
        (DataType.Int32, "Int32"), (DataType.UInt32, "UInt32"), (DataType.Int64, "Int64"), (DataType.UInt64, "UInt64"), (DataType.Int128, "Int128"),
        (DataType.UInt128, "UInt128"), (DataType.Int256, "Int256"), (DataType.UInt256, "UInt256"), (DataType.Single, "Float32"), (DataType.Double, "Float64"),
        (DataType.Guid, "UUID"), (DataType.IPv4, "IPv4"), (DataType.IPv6, "IPv6"), (DataType.Json, "JSON"),
        (DataType.Char, "String"), (DataType.VarChar, "String"), (DataType.Text, "String"), (DataType.NChar, "String"), (DataType.NVarChar, "String"),
        (DataType.NText, "String"), (DataType.Binary, "String"), (DataType.VarBinary, "String"), (DataType.Blob, "String"),
        (DataType.Date, "Date32"), (DataType.Date32, "Date32"), (DataType.DateTime, Timestamp), (DataType.DateTime2, Timestamp), (DataType.DateTimeOffset, Timestamp),
        (DataType.DateTime64, Timestamp));
    private static readonly HashMap<Type, string> s_members = HashMap((typeof(Instant), Timestamp), (typeof(LocalDate), "Date32"));
    private static readonly HashSet<Type> s_vectors = HashSet(typeof(float[]), typeof(ReadOnlyMemory<float>));
    private static readonly HashSet<DataType> s_decimals = HashSet(DataType.Decimal, DataType.Decimal32, DataType.Decimal64, DataType.Decimal128, DataType.Decimal256);
    private static readonly HashMap<ColumnCodec, string> s_codecs = HashMap(
        (ColumnCodec.DoubleDelta, "DoubleDelta, ZSTD"), (ColumnCodec.Gorilla, "Gorilla"), (ColumnCodec.Delta, "Delta, ZSTD"), (ColumnCodec.Zstd, "ZSTD"), (ColumnCodec.Lz4, "LZ4"));

    private static Fin<string> Typed(ColumnDescriptor column) {
        Type member = Nullable.GetUnderlyingType(column.MemberType)
            ?? (column.MemberType is { IsGenericType: true } held && held.GetGenericTypeDefinition() == typeof(Option<>) ? held.GenericTypeArguments[0] : column.MemberType);
        DataType stored = column.GetDbDataType(true).DataType;
        return (Some("Array(Float32)").Filter(_ => s_vectors.Contains(member))
                || (s_members.Find(member)
                        || s_types.Find(stored)
                        || Some(stored).Filter(static type => s_decimals.Contains(type))
                            .Map(_ => string.Create(CultureInfo.InvariantCulture, $"Decimal({column.Precision ?? 38}, {column.Scale ?? 9})")))
                    .Map(type => column.CanBeNull ? $"Nullable({type})" : type))
            .ToFin(Fault.Of(DataReason.Invalid, (column.ColumnName, column.MemberType)));
    }

    // --- [CATALOG]

    [GeneratedRegex(@"^(?<engine>.+?)(?: PARTITION BY .+?)?(?: PRIMARY KEY .+?)?(?: ORDER BY .+?)?(?: SAMPLE BY .+?)?(?: TTL (?<ttl>.+?))?(?: SETTINGS .+)?$")]
    private static partial Regex Clauses { get; }

    [GeneratedRegex(@"\(\d+\)")]
    private static partial Regex Levels { get; }

    private static string Unquoted(string text) => text.Replace("`", "", StringComparison.Ordinal);

    // --- [DIFF]

    public override Seq<SchemaStep> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => layouts.Find(typeof(T)).Filter(_ => specs.IsEmpty).Match(
            Some: layout => Laid(layout, mapping.GetEntityDescriptor(typeof(T)), retirements),
            None: () => [new SchemaStep.Hazard(mapping.GetEntityDescriptor(typeof(T)).TableName, typeof(T).Name)]);

    private Seq<SchemaStep> Laid<T>(TableLayout layout, EntityDescriptor entity, Seq<Retirement<T>> retirements) where T : class {
        string name = entity.TableName;
        string table = ClickHouseInterpreter.Quote(name);
        string rebuilt = ClickHouseInterpreter.Quote($"{name}_rebuild");
        Seq<(string Name, Fin<string> Type)> typed = toSeq(entity.Columns).Map(static column => (column.ColumnName, Typed(column)));
        Seq<(string Name, string Type)> desired = typed.Choose(static column => column.Type.ToOption().Map(type => (column.Name, type)));
        Seq<(string From, string To)> renamed = retirements.Choose(retirement => retirement is Retirement<T>.RenamedColumn { From: var from, To: var to }
            ? Optional(entity[to.MemberName]).Map(held => (from, held.ColumnName))
            : None);
        Seq<string> dropped = retirements.Choose(static retirement => retirement is Retirement<T>.DroppedColumn { Column: var column } ? Some(column) : None);
        Seq<string> retyped = retirements.Choose(retirement => retirement is Retirement<T>.RetypedColumn { Column: var column }
            ? Optional(entity[column.MemberName]).Map(static held => held.ColumnName)
            : None);
        Option<SystemTable> live = tables.Find(held => held.Name == name)
            || retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var from } ? Some(from) : None).Head
                .Bind(from => tables.Find(held => held.Name == from));
        Option<(string Engine, Option<string> Ttl)> parsed = live
            .Map(static held => Clauses.Match(Unquoted(held.EngineFull)))
            .Map(static clauses => (clauses.Groups["engine"].Value, Some(clauses.Groups["ttl"]).Filter(static group => group.Success).Map(static group => group.Value)));
        Seq<SystemColumn> present = live.ToSeq().Bind(held => columns.Filter(column => column.Table == held.Name));
        Option<string> expiry = layout.Ttl.Map(static held =>
            string.Create(CultureInfo.InvariantCulture, $"toDateTime({ClickHouseInterpreter.Quote(held.Column)}) + toIntervalSecond({(long)held.After.TotalSeconds})"));
        Func<string, Option<string>> codec = column => layout.Codecs.Find(column).Map(static held => $"CODEC({s_codecs[held]})");
        Func<(string Name, string Type), string> defined = column =>
            $"{ClickHouseInterpreter.Quote(column.Name)} {column.Type}{codec(column.Name).Map(static text => $" {text}").IfNone("")}";
        Func<string, string> created = target => $"CREATE TABLE {target} ({string.Join(", ", desired.Map(defined))}) ENGINE = {layout.Engine} "
            + $"ORDER BY ({string.Join(", ", layout.OrderBy.Map(ClickHouseInterpreter.Quote))})"
            + layout.PartitionBy.Map(static partition => $" PARTITION BY {ClickHouseInterpreter.Quote(partition)}").IfNone("")
            + expiry.Map(static ttl => $" TTL {ttl}").IfNone("");
        bool restructured = parsed.Exists(held => held.Engine != Unquoted(layout.Engine))
            || live.Exists(held => held.SortingKey != string.Join(", ", layout.OrderBy) || held.PartitionKey != layout.PartitionBy.IfNone(""));
        Seq<(string To, string From)> carried = desired.Choose(wanted => present.Exists(found => found.Name == wanted.Name)
            ? Some((To: wanted.Name, From: wanted.Name))
            : renamed.Find(pair => pair.To == wanted.Name && present.Exists(found => found.Name == pair.From)).Map(pair => (To: wanted.Name, pair.From)));
        Seq<SchemaStep> hazards = typed.Choose(column => column.Type.IsFail ? Some<SchemaStep>(new SchemaStep.Hazard(name, column.Name)) : None)
            + present
                .Filter(found => !desired.Exists(wanted => wanted.Name == found.Name) && !renamed.Exists(pair => pair.From == found.Name) && !dropped.Exists(column => column == found.Name))
                .Map(SchemaStep (found) => new SchemaStep.Hazard(name, found.Name))
            + desired
                .Filter(wanted => present.Exists(found => found.Name == wanted.Name && found.Type != wanted.Type) && !retyped.Exists(column => column == wanted.Name))
                .Map(SchemaStep (wanted) => new SchemaStep.Hazard(name, wanted.Name));
        Seq<SchemaStep> rebuilding = [
            new SchemaStep.Rebuild(name, [
                created(rebuilt),
                $"INSERT INTO {rebuilt} ({string.Join(", ", carried.Map(static pair => ClickHouseInterpreter.Quote(pair.To)))}) "
                + $"SELECT {string.Join(", ", carried.Map(static pair => ClickHouseInterpreter.Quote(pair.From)))} FROM {table}",
                $"EXCHANGE TABLES {rebuilt} AND {table}",
                $"DROP TABLE {rebuilt}",
            ]),
        ];
        Seq<SchemaStep> altered = renamed
                .Filter(pair => present.Exists(found => found.Name == pair.From) && !present.Exists(found => found.Name == pair.To))
                .Map(SchemaStep (pair) => new SchemaStep.Alter(name, $"ALTER TABLE {table} RENAME COLUMN {ClickHouseInterpreter.Quote(pair.From)} TO {ClickHouseInterpreter.Quote(pair.To)}"))
            + desired
                .Filter(wanted => !present.Exists(found => found.Name == wanted.Name) && !carried.Exists(pair => pair.To == wanted.Name))
                .Map(SchemaStep (wanted) => new SchemaStep.Alter(name, $"ALTER TABLE {table} ADD COLUMN {defined(wanted)}"))
            + desired.Bind(wanted => present.Find(found => found.Name == wanted.Name).ToSeq().Bind(found => Seq(
                    Some<SchemaStep>(new SchemaStep.Rebuild(name, [$"ALTER TABLE {table} MODIFY COLUMN {ClickHouseInterpreter.Quote(wanted.Name)} {wanted.Type}"]))
                        .Filter(_ => found.Type != wanted.Type && retyped.Exists(column => column == wanted.Name)),
                    Some((Desired: codec(wanted.Name), Live: Some(Levels.Replace(found.CompressionCodec, "")).Filter(static text => text.Length > 0)))
                        .Filter(static pair => pair.Desired != pair.Live)
                        .Map(SchemaStep (pair) => new SchemaStep.Alter(name, pair.Desired.Match(
                            Some: text => $"ALTER TABLE {table} MODIFY COLUMN {ClickHouseInterpreter.Quote(wanted.Name)} {text}",
                            None: () => $"ALTER TABLE {table} MODIFY COLUMN {ClickHouseInterpreter.Quote(wanted.Name)} REMOVE CODEC"))))
                .Somes()))
            + Some((Desired: expiry.Map(Unquoted), Live: parsed.Bind(static held => held.Ttl)))
                .Filter(static pair => pair.Desired != pair.Live)
                .Map(SchemaStep (_) => new SchemaStep.Alter(name, expiry.Match(Some: ttl => $"ALTER TABLE {table} MODIFY TTL {ttl}", None: () => $"ALTER TABLE {table} REMOVE TTL")))
                .ToSeq()
            + present
                .Filter(found => dropped.Exists(column => column == found.Name) && !desired.Exists(wanted => wanted.Name == found.Name))
                .Map(SchemaStep (found) => new SchemaStep.Alter(name, $"ALTER TABLE {table} DROP COLUMN {ClickHouseInterpreter.Quote(found.Name)}"));
        return hazards + live.Match(
            None: () => [new SchemaStep.Create(name, created(table))],
            Some: held => (held.Name == name ? [] : Seq<SchemaStep>(new SchemaStep.Alter(name, $"RENAME TABLE {ClickHouseInterpreter.Quote(held.Name)} TO {table}")))
                + (restructured ? rebuilding : altered));
    }
}
