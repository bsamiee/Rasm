using System.Globalization;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using LinqToDB.Mapping;
using Microsoft.Extensions.Logging;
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

    public sealed record Collapsing(ColumnRef<T> Sign, Option<ColumnRef<T>> Version = default) : MergeEngine<T>;

    internal Fin<string> Clause(Func<ColumnRef<T>, Fin<string>> quoted)
        => this switch {
            MergeTree => "MergeTree",
            Aggregating => "AggregatingMergeTree",
            Summing { Columns.IsEmpty: true } => "SummingMergeTree",
            Summing { Columns: var columns } => columns.Traverse(quoted).As().Map(static names => $"SummingMergeTree(({string.Join(", ", names)}))"),
            Replacing { Version.IsNone: true, IsDeleted.IsSome: true } => Fault.Of(DataReason.Invalid, (Row: typeof(T), Engine: this)),
            Replacing { Version: var version, IsDeleted: var deleted } => (version.ToSeq() + deleted.ToSeq())
                .Traverse(quoted)
                .As()
                .Map(static names => $"ReplacingMergeTree({string.Join(", ", names)})"),
            Collapsing { Sign: var sign, Version: var version } => (quoted(sign), version.Traverse(quoted).As())
                .Apply(static (column, revision) => revision.Map(name => $"VersionedCollapsingMergeTree({column}, {name})")
                    .IfNone(() => $"CollapsingMergeTree({column})"))
                .As(),
        };
}

public sealed record TableStorage<T>(MergeEngine<T> Engine, Seq<ColumnRef<T>> OrderBy, Option<ColumnRef<T>> PartitionBy = default,
    Option<(ColumnRef<T> Timestamp, NodaTime.Duration After)> Ttl = default, Seq<(ColumnRef<T> Column, ColumnCodec Codec)> Codecs = default) where T : class {
    internal Fin<TableLayout> Layout(EntityDescriptor entity) {
        Fin<string> Named(ColumnRef<T> column) => entity.Described(column.MemberName).Map(static held => held.ColumnName);

        Fin<string> Quoted(ColumnRef<T> column) => Named(column).Map(ClickHouseTypes.Quoted);

        Fin<(string Column, ColumnCodec Codec)> Coded((ColumnRef<T> Column, ColumnCodec Codec) pair) => Named(pair.Column).Map(name => (Column: name, pair.Codec));

        Fin<string> Expiry((ColumnRef<T> Timestamp, NodaTime.Duration After) expiry)
            => from allowed in Fault.Unless(expiry.After >= NodaTime.Duration.FromSeconds(1), DataReason.Invalid, (Row: typeof(T), Ttl: expiry))
               from column in Quoted(expiry.Timestamp)
               let seconds = expiry.After.ToInt128Nanoseconds() / NodaConstants.NanosecondsPerSecond
               select string.Create(CultureInfo.InvariantCulture, $"toDateTime({column}) + toIntervalSecond({seconds})");

        Fin<HashMap<string, ColumnCodec>> Unique(Seq<(string Column, ColumnCodec Codec)> codecs)
            => Fault.Unless(codecs.Map(static pair => pair.Column).Distinct().Count == codecs.Count, DataReason.Invalid, (Row: typeof(T), Codecs))
                .Map(_ => toHashMap(codecs));

        Fin<Seq<string>> Ordered(Seq<string> columns)
            => Fault.Unless(columns.Distinct().Count == columns.Count, DataReason.Invalid, (Row: typeof(T), OrderBy)).Map(_ => columns);

        return (Engine.Clause(Quoted), OrderBy.Traverse(Named).As().Bind(Ordered), PartitionBy.Traverse(Quoted).As(), Ttl.Traverse(Expiry).As(), Codecs.Traverse(Coded).As().Bind(Unique))
            .Apply((engine, sorted, partition, ttl, codecs) => {
                string order = sorted.Map(ClickHouseTypes.Quoted) switch {
                    [] => "tuple()",
                    [var name] => name,
                    var names => $"({string.Join(", ", names)})",
                };
                string clause = partition.Map(static column => $" PARTITION BY {column}").IfNone("");
                return new TableLayout(Engine is MergeEngine<T>.Replacing ? Some(sorted) : None, $"{engine}{clause} ORDER BY {order}", ttl, codecs);
            })
            .As();
    }
}

internal sealed record TableLayout(Option<Seq<string>> ReplacementKey, string Structure, Option<string> Ttl, HashMap<string, ColumnCodec> Codecs) {
    internal string Clauses => Ttl.Map(ttl => $"{Structure} TTL {ttl}").IfNone(Structure);
}

public sealed record ClickHouseAddress(string Connection, Option<StoreSchema> Schema = default) : StoreAddress {
    private HashMap<Type, Func<EntityDescriptor, Fin<TableLayout>>> Layouts { get; init; }

    internal Option<ILoggerFactory> Loggers { get; init; }

    public int KeyBatchSize { get; init; } = 1_000;

    public ClickHouseAddress WithTable<T>(TableStorage<T> storage) where T : class => this with { Layouts = Layouts.AddOrUpdate(typeof(T), storage.Layout) };

    public static Operation<Unit> Optimize<T>(OptimizeMode mode) where T : class => Operation.For<ClickHouseInterpreter, Unit>(Replay.Idempotent, (engine, scope) => engine.Optimize<T>(mode, scope));

    public static Operation<TResult> Export<TResult>(string query, Func<Stream, CancellationToken, ValueTask<TResult>> consume, QueryOptions? options = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.Export(query, consume, options, scope));

    public static Operation<Unit> Import<T>(string format, IO<Stream> source, Seq<ColumnRef<T>> columns = default, QueryOptions? options = null) where T : class
        => Operation.For<ClickHouseInterpreter, Unit>(Replay.Once, (engine, scope) => engine.Import(format, source, columns, options, scope));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from valid in IO.lift(Fault.Unless(KeyBatchSize > 0, DataReason.Invalid, (Address: typeof(ClickHouseAddress), KeyBatchSize)))
           let schema = Schema.IfNone(StoreSchema.Empty)
           let mapping = ClickHouseSchema.Mapped(schema)
           from layouts in IO.lift(toSeq(Layouts.AsIterable())
               .Traverse(table => table.Value(mapping.GetEntityDescriptor(table.Key)).Map(layout => (table.Key, Value: layout)))
               .As())
           from settings in (
                   from parsed in IO.lift(() => new ClickHouseClientSettings(Connection) { LoggerFactory = Loggers.ValueUnsafe() })
                   from validated in IO.lift(parsed.Validate)
                   select parsed)
               .MapFail(static error => Fault.Of(DataReason.Invalid, typeof(ClickHouseAddress), inner: error))
           let reading = new ClickHouseClientSettings(settings) { JsonReadMode = JsonReadMode.None, JsonWriteMode = JsonWriteMode.None }
           from access in IO.lift(() => new ClickHouseDataSource(reading))
               .Using(probe => IO.liftAsync(env => probe.GetClient().ExecuteScalarAsync("SELECT toUInt64(getSetting('readonly'))", cancellationToken: env.Token)))
               .Map(level => level switch {
                   0UL => (Settings: new ClickHouseClientSettings(settings) { CustomSettings = { ["mutations_sync"] = 2 } }, Writable: true),
                   2UL => (Settings: settings, Writable: false),
                   _ => (Settings: reading, Writable: false),
               })
               .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseAddress), error))
           select (StoreInterpreter)new ClickHouseInterpreter(
               now,
               new ClickHouseDatabase(new ClickHouseDataSource(access.Settings), mapping, schema, toHashMap(layouts), KeyBatchSize, access.Writable),
               None);
}
