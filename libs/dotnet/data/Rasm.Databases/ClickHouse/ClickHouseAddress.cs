using System.Collections.Generic;
using System.Data.Common;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.ADO.Parameters;
using ClickHouse.Driver.Diagnostic;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

public enum OptimizeMode {
    Merge,
    Final,
}

public enum ClickHouseReadMode {
    Physical,
    Logical,
}

public enum ClickHouseMutationMode {
    SubmitAsync = 0,
    WaitLocal = 1,
    WaitReplicas = 2,
}

public closed record ClickHouseMutationOutcome(string QueryId) {
    public sealed record LightweightDeleted(string QueryId) : ClickHouseMutationOutcome(QueryId);
    public sealed record Submitted(string QueryId) : ClickHouseMutationOutcome(QueryId);
    public sealed record Completed(string QueryId, ClickHouseMutationMode Mode) : ClickHouseMutationOutcome(QueryId);
}

public readonly union ClickHouseSource(string, ClickHouseClientSettings, ClickHouseDataSource);

public sealed class ClickHouseTables {
    private readonly IDataContext _context;
    private readonly HashMap<Type, TableLayout> _layouts;

    internal ClickHouseTables(IDataContext context, HashMap<Type, TableLayout> layouts) => (_context, _layouts) = (context, layouts);

    public ITable<T> Table<T>(ClickHouseReadMode mode = ClickHouseReadMode.Physical) where T : class
        => mode switch {
            ClickHouseReadMode.Physical => _context.GetTable<T>(),
            ClickHouseReadMode.Logical when _layouts.Find(typeof(T)).Exists(static layout => layout.Replacement.IsSome)
                => _context.GetTable<T>().AsClickHouse().FinalHint(),
            ClickHouseReadMode.Logical => throw Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(T), Mode: mode)).ToException(),
        };
}

public sealed record ClickHouseAddress(ClickHouseSource Source, Option<StoreSchema> Schema = default) : StoreAddress, IHostedStoreAddress {
    public const string ExperimentalTcpDiagnosticId = "DATACHTCP01";

    private HashMap<Type, Func<EntityDescriptor, Fin<TableLayout>>> Layouts { get; init; }
    internal Option<ILoggerFactory> Loggers { get; init; }
    public int KeyBatchSize { get; init; } = 1_000;
    public int InsertBatchSize { get; init; } = 10_000;

    TelemetryPlan IHostedStoreAddress.Telemetry => new(TraceSources: [ClickHouseDiagnosticsOptions.ActivitySourceName]);

    // --- [CONNECTION]

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with { Loggers = Optional(provider.GetService<ILoggerFactory>()) };

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) {
        static IO<object?> ProbeReadOnly(ClickHouseDataSource source)
            => IO.liftAsync(env => source.GetClient().ExecuteScalarAsync(ClickHouseAccess.ReadOnly, cancellationToken: env.Token));

        static bool IsReadOnlyError(Error error)
            => error.Exception.Exists(static thrown => thrown is ClickHouseServerException { ErrorCode: (int)ClickHouseErrorCode.ReadOnly });

        Fin<HashMap<Type, TableLayout>> ResolveLayouts(MappingSchema mapping)
            => toSeq(Layouts.AsIterable())
                .Traverse(table => table.Value(mapping.GetEntityDescriptor(table.Key))
                    .Map(layout => (table.Key, Value: layout))).As().Map(static layouts => toHashMap(layouts));

        IO<(ClickHouseDataSource Source, bool Owned, bool Writable)> Open()
            => Source switch {
                ClickHouseDataSource borrowed => ClickHouseAccess.Borrow(borrowed, ProbeReadOnly, IsReadOnlyError),
                ClickHouseClientSettings settings => Owned(() => new ClickHouseClientSettings(settings) { LoggerFactory = settings.LoggerFactory ?? Loggers.ValueUnsafe() }),
                string connection when !string.IsNullOrWhiteSpace(connection) => Owned(() => new ClickHouseClientSettings(connection) { LoggerFactory = Loggers.ValueUnsafe() }),
                string or null => IO.fail<(ClickHouseDataSource, bool, bool)>(Fault.Of(StorageReason.Invalid, typeof(ClickHouseAddress))),
            };

        static IO<(ClickHouseDataSource Source, bool Owned, bool Writable)> Owned(Func<ClickHouseClientSettings> create)
            => (from settings in IO.lift(create)
                from validated in IO.lift(settings.Validate)
                select settings).MapFail(static error => Fault.Of(StorageReason.Invalid, typeof(ClickHouseAddress), inner: error))
                .Bind(static settings => ClickHouseAccess.Open(
                    IO.lift(() => new ClickHouseDataSource(settings)),
                    Some(IO.lift(() => new ClickHouseDataSource(new ClickHouseClientSettings(settings) {
                        JsonReadMode = JsonReadMode.None,
                        JsonWriteMode = JsonWriteMode.None,
                    }))),
                    ProbeReadOnly,
                    IsReadOnlyError));

        return from valid in IO.lift(Fault.Unless(KeyBatchSize > 0 && InsertBatchSize > 0, StorageReason.Invalid, (Address: typeof(ClickHouseAddress), KeyBatchSize, InsertBatchSize)))
               let schema = Schema.IfNone(StoreSchema.Empty)
               let mapping = new MappingSchema(schema.Mapping, ClickHouseTypes.Schema)
               from layouts in IO.lift(ResolveLayouts(mapping))
               from opened in Open().MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseAddress), error))
               from interpreter in IO.lift(() => new ClickHouseDatabase(opened.Source, opened.Owned, mapping, schema, layouts, KeyBatchSize, InsertBatchSize, opened.Writable))
                   .Transferring(database => IO.lift<StoreInterpreter>(() => new ClickHouseInterpreter(now, database, None)))
               select interpreter;
    }

    // --- [TABLES]

    public ClickHouseAddress WithTable<T>(TableStorage<T> storage) where T : class => this with { Layouts = Layouts.AddOrUpdate(typeof(T), storage.Layout) };

    public static Operation<Seq<SchemaStep>> ReconcileWithWritesPaused(Func<IO<Seq<SchemaStep>>, IO<Seq<SchemaStep>>> withWritesPaused)
        => Operation.For<ClickHouseInterpreter, Seq<SchemaStep>>(Replay.Once, (engine, scope) =>
            engine.Reconcile(SchemaMode.ApplyAllowRebuild, scope, Some(withWritesPaused)));

    public static Operation<Unit> Optimize<T>(OptimizeMode mode) where T : class
        => Operation.For<ClickHouseInterpreter, Unit>(Replay.Idempotent, (engine, scope) => engine.Optimize<T>(mode, scope));

    public static Operation<TResult> Export<TResult>(string query, Func<Stream, CancellationToken, ValueTask<TResult>> consume, QueryOptions? options = null,
        string? format = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.Export(query, Optional(format), consume, options, scope));

    public static Operation<Unit> Import<T>(string format, IO<Stream> source, Seq<ColumnRef<T>> columns = default, QueryOptions? options = null, bool compress = true) where T : class
        => Operation.For<ClickHouseInterpreter, Unit>(Replay.Once, (engine, scope) => engine.Import(format, source, columns, options, compress, scope));

    // --- [QUERIES]

    public static Operation<Seq<T>> Select<T>(ClickHouseReadMode mode, RowQuery<T>? query = null, Func<EntityDescriptor, Seq<ColumnDescriptor>>? uniqueKey = null)
        where T : class
        => Operation.For<ClickHouseInterpreter, Seq<T>>(Replay.Idempotent, (engine, _) => engine.SelectMode(mode, query ?? new RowQuery<T>(), uniqueKey));

    public static Operation<long> Count<T>(ClickHouseReadMode mode, Option<Filter<T>> where = default) where T : class
        => Operation.For<ClickHouseInterpreter, long>(Replay.Idempotent, (engine, _) => engine.CountMode(mode, where));

    public static Operation<bool> Exists<T>(ClickHouseReadMode mode, Option<Filter<T>> where = default) where T : class
        => Operation.For<ClickHouseInterpreter, bool>(Replay.Idempotent, (engine, _) => engine.ExistsMode(mode, where));

    public static Operation<Seq<TResult>> Query<TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TResult>> build)
        => Operation.For<ClickHouseInterpreter, Seq<TResult>>(Replay.Idempotent, (engine, _) => engine.QueryWithTables(build));

    public static Operation<TResult> Stream<TRow, TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, _) => engine.StreamWithTables(build, consume));

    public static Operation<TResult> QuerySql<TResult>(string sql, Func<DbDataReader, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseParameterCollection? parameters = null, QueryOptions? options = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.QuerySql(sql, parameters, options, consume, scope));

    // --- [WRITES]

    public static Operation<long> AppendVersioned<T>(Seq<T> rows, bool tombstones = false) where T : class
        => Operation.For<ClickHouseInterpreter, long>(Replay.Idempotent, (engine, scope) => engine.AppendVersioned(rows, scope, tombstones));

    public static Operation<ClickHouseMutationOutcome> LightweightDelete<T>(Filter<T> where, Option<string> queryId = default) where T : class
        => Operation.For<ClickHouseInterpreter, ClickHouseMutationOutcome>(Replay.Idempotent, (engine, scope) => engine.LightweightDelete(where, queryId, scope));

    public static Operation<ClickHouseMutationOutcome> MutateUpdate<T>(Filter<T> where, Seq<FieldUpdate<T>> updates,
        ClickHouseMutationMode mode = ClickHouseMutationMode.WaitReplicas, Option<string> queryId = default) where T : class
        => Mutate(where, Some(updates), mode, queryId);

    public static Operation<ClickHouseMutationOutcome> MutateDelete<T>(Filter<T> where,
        ClickHouseMutationMode mode = ClickHouseMutationMode.WaitReplicas, Option<string> queryId = default) where T : class
        => Mutate(where, None, mode, queryId);

    private static Operation<ClickHouseMutationOutcome> Mutate<T>(Filter<T> where, Option<Seq<FieldUpdate<T>>> updates, ClickHouseMutationMode mode,
        Option<string> queryId) where T : class
        => Operation.For<ClickHouseInterpreter, ClickHouseMutationOutcome>(
            mode is ClickHouseMutationMode.SubmitAsync ? Replay.Once : Replay.Idempotent,
            (engine, scope) => engine.Mutate(where, updates, mode, queryId, scope));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ClickHouseAccess {
    internal const string ReadOnly = "SELECT toUInt64(getSetting('readonly'))";

    internal static IO<(T Source, bool Owned, bool Writable)> Borrow<T>(T source, Func<T, IO<object?>> probe, Func<Error, bool> readOnly)
        => probe(source).Map(level => (Source: source, Owned: false, Writable: level is 0UL))
            | @catch(readOnly, _ => IO.pure((Source: source, Owned: false, Writable: false)));

    internal static IO<(T Source, bool Owned, bool Writable)> Open<T>(IO<T> acquire, Option<IO<T>> compatibility,
        Func<T, IO<object?>> probe, Func<Error, bool> readOnly) where T : IAsyncDisposable
        => compatibility.Match(
            Some: fallback => acquire.Using(
                    source => probe(source).Map(level => level switch {
                        0UL or 2UL => Some((Source: source, Owned: true, Writable: level is 0UL)),
                        _ => Option<(T Source, bool Owned, bool Writable)>.None,
                    }) | @catch(readOnly, static _ => IO.pure(Option<(T Source, bool Owned, bool Writable)>.None)),
                    static (source, outcome) => outcome.Exists(static kept => kept.IsSome) ? unitIO : IO.liftVAsync(() => source.DisposeAsync().ToUnit()))
                .Bind(found => found.Match(
                    Some: static kept => IO.pure(kept),
                    None: () => fallback.Transferring(source => probe(source).Map(_ => (Source: source, Owned: true, Writable: false))))),
            None: () => acquire.Transferring(source => probe(source).Map(level => (Source: source, Owned: true, Writable: level is 0UL))));
}
