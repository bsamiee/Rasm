using System.Globalization;
using ClickHouse.Driver.ADO;
using LinqToDB.Data;
using LinqToDB.Mapping;
using Microsoft.Extensions.Logging;
using NodaTime;
using Rasm.Data.Records;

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
    internal Fin<TableLayout> Layout(MappingSchema mapping) {
        Func<ColumnRef<T>, Fin<string>> named = column => Optional(mapping.GetEntityDescriptor(typeof(T))[column.MemberName])
            .Map(static held => held.ColumnName)
            .ToFin(Fault.Of(DataReason.Invalid, (Row: typeof(T), Column: column.MemberName)));
        Func<Seq<ColumnRef<T>>, Fin<Seq<string>>> quoted = columns => columns.Traverse(column => named(column).Map(ClickHouseTypes.Quoted)).As();
        return (Engine switch {
            MergeEngine<T>.MergeTree => "MergeTree",
            MergeEngine<T>.Aggregating => "AggregatingMergeTree",
            MergeEngine<T>.Summing { Columns.IsEmpty: true } => "SummingMergeTree",
            MergeEngine<T>.Summing { Columns: var columns } => quoted(columns).Map(static names => $"SummingMergeTree(({string.Join(", ", names)}))"),
            MergeEngine<T>.Replacing { Version.IsNone: true, IsDeleted.IsSome: true } => Fault.Of(DataReason.Invalid, (Row: typeof(T), Engine)),
            MergeEngine<T>.Replacing { Version: var version, IsDeleted: var deleted } => quoted(version.ToSeq() + deleted.ToSeq())
                .Map(static names => $"ReplacingMergeTree({string.Join(", ", names)})"),
        },
                quoted(OrderBy).Map(static names => names switch {
                    [] => "tuple()",
                    [var name] => name,
                    _ => $"({string.Join(", ", names)})",
                }),
                PartitionBy.Traverse(column => named(column).Map(ClickHouseTypes.Quoted)).As(),
                Ttl.Traverse(expiry => named(expiry.Timestamp)
                        .Map(column => string.Create(CultureInfo.InvariantCulture, $"toDateTime({ClickHouseTypes.Quoted(column)}) + toIntervalSecond({(long)expiry.After.TotalSeconds})")))
                    .As(),
                Codecs.Traverse(coded => named(coded.Column).Map(column => (column, coded.Codec))).As())
            .Apply(static (engine, order, partition, ttl, codecs) => new TableLayout(
                partition.Match(Some: column => $"{engine} PARTITION BY {column} ORDER BY {order}", None: () => $"{engine} ORDER BY {order}"),
                ttl,
                toHashMap(codecs)))
            .As();
    }
}

internal sealed record TableLayout(string Structure, Option<string> Ttl, HashMap<string, ColumnCodec> Codecs) {
    internal string Clauses => Ttl.Match(Some: ttl => $"{Structure} TTL {ttl}", None: () => Structure);
}

public sealed record ClickHouseAddress(string Connection, Option<StoreSchema> Schema = default) : StoreAddress {
    internal HashMap<Type, Func<MappingSchema, Fin<TableLayout>>> Layouts { get; init; }

    internal Option<ILoggerFactory> Loggers { get; init; }

    public ClickHouseAddress WithTable<T>(TableStorage<T> storage) where T : class => this with { Layouts = Layouts.AddOrUpdate(typeof(T), storage.Layout) };

    public static Op<Unit> Optimize<T>(OptimizeMode mode) where T : class => new TableOptimize<T>(mode);

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from mapping in IO.lift(() => new MappingSchema(Schema.IfNone(StoreSchema.Empty).Mapping, ClickHouseTypes.Schema))
           from layouts in IO.lift(toSeq(Layouts.AsIterable()).Traverse(table => table.Value(mapping).Map(layout => (table.Key, layout))).As())
           from source in IO
               .lift(() => new ClickHouseDataSource(new ClickHouseClientSettings(Connection) {
                   LoggerFactory = Loggers.ValueUnsafe(),
                   CustomSettings = { ["session_timezone"] = "UTC" },
               }))
               .MapFail(static error => Fault.Of(DataReason.Invalid, typeof(ClickHouseAddress), inner: error))
           select (StoreInterpreter)new ClickHouseInterpreter(now, new ClickHouseDatabase(source, mapping, Schema, toHashMap(layouts)), None);
}

file sealed record TableOptimize<T>(OptimizeMode Mode) : Op<Unit> where T : class {
    protected override bool IsIdempotent => true;

    protected override Fin<IO<IO<Unit>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => (target, scope.IsNone) switch {
            (ClickHouseInterpreter clickHouse, true) => ClickHouseInterpreter.Ran(clickHouse.Database.Rows, rows => IO
                .liftAsync(env => rows.ExecuteAsync(
                    Mode switch {
                        OptimizeMode.Merge => $"OPTIMIZE TABLE {ClickHouseTypes.Quoted(clickHouse.Database.Mapping.GetEntityDescriptor(typeof(T)).TableName)}",
                        OptimizeMode.Final => $"OPTIMIZE TABLE {ClickHouseTypes.Quoted(clickHouse.Database.Mapping.GetEntityDescriptor(typeof(T)).TableName)} FINAL",
                    },
                    env.Token))
                .Map(static _ => unit)),
            _ => Fault.Of(DataReason.Unsupported, (Operation: this, Engine: target.GetType(), Scope: scope)),
        };
}
