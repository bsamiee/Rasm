using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using ClickHouse.Driver.Tcp;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public readonly union ClickHouseTcpSource(string, ClickHouseTcpClientOptions, ClickHouseTcpClient, ClickHouseTcpDataSource);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpWriteReceipt(Seq<string> QueryIds);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpAddress(ClickHouseTcpSource Source) : StoreAddress, IHostedStoreAddress {
    internal Option<ILoggerFactory> Loggers { get; init; }
    public int InsertBatchSize { get; init; } = new ClickHouseTcpInsertOptions().MaxRowsPerBlock.GetValueOrDefault();

    TelemetryPlan IHostedStoreAddress.Telemetry => new(TraceSources: [ClickHouseTcpDiagnostics.ActivitySourceName]);

    // --- [CONNECTION]

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with { Loggers = Optional(provider.GetService<ILoggerFactory>()) };

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) {
        static IO<object?> ProbeReadOnly(IClickHouseTcpClient client)
            => IO.liftVAsync(env => client.ExecuteScalarAsync(ClickHouseAccess.ReadOnly, cancellationToken: env.Token));

        static bool IsReadOnlyError(Error error)
            => error.Exception.Exists(static thrown => thrown is ClickHouseTcpServerException { Code: ClickHouseErrorCode.ReadOnly });

        IO<(IClickHouseTcpClient Source, bool Owned, bool Writable)> OpenOwned(IO<ClickHouseTcpClientOptions> parse)
            => parse
                .Map(parsed => parsed.LoggerFactory is null && Loggers.IsSome
                    ? parsed with { LoggerFactory = Loggers.ValueUnsafe() }
                    : parsed)
                .MapFail(static error => Fault.Of(StorageReason.Invalid, typeof(ClickHouseTcpAddress), inner: error))
                .Bind(static options => ClickHouseAccess.Open(
                        IO.lift(() => new ClickHouseTcpClient(options))
                            .MapFail(static error => Fault.Of(StorageReason.Invalid, typeof(ClickHouseTcpAddress), inner: error)),
                        options.SendJsonAndDynamicSerializationSettings
                            ? Some(IO.lift(() => new ClickHouseTcpClient(options with { SendJsonAndDynamicSerializationSettings = false })))
                            : None,
                        ProbeReadOnly,
                        IsReadOnlyError)
                    .Map(static opened => (Source: (IClickHouseTcpClient)opened.Source, opened.Owned, opened.Writable)));

        IO<(IClickHouseTcpClient Source, bool Owned, bool Writable)> Open()
            => Source switch {
                string connection => OpenOwned(IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(connection), StorageReason.Invalid, typeof(ClickHouseTcpAddress)))
                    .Bind(_ => IO.lift(() => ClickHouseTcpClientOptions.FromConnectionString(connection)))),
                ClickHouseTcpClientOptions options => OpenOwned(IO.pure(options)),
                ClickHouseTcpClient client => ClickHouseAccess.Borrow<IClickHouseTcpClient>(client, ProbeReadOnly, IsReadOnlyError),
                ClickHouseTcpDataSource dataSource => ClickHouseAccess.Borrow(dataSource.GetClient(), ProbeReadOnly, IsReadOnlyError),
                null => IO.fail<(IClickHouseTcpClient, bool, bool)>(Fault.Of(StorageReason.Invalid, typeof(ClickHouseTcpAddress))),
            };

        return from valid in IO.lift(Fault.Unless(InsertBatchSize > 0, StorageReason.Invalid, (Address: typeof(ClickHouseTcpAddress), InsertBatchSize)))
               from opened in Open().MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseTcpAddress), error))
               select (StoreInterpreter)new ClickHouseTcpInterpreter(now, opened.Source, opened.Owned, opened.Writable, InsertBatchSize);
    }

    // --- [INSERTS]

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, Seq<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => InsertRows(table, rows.AsEnumerable().ToAsyncEnumerable(), columns, options);

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertRows(table, rows, columns, options, scope));

    public static Operation<ClickHouseTcpWriteReceipt> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertColumns(table, columns, options, scope));

    // --- [QUERIES]

    public static Operation<TState> StreamBlocks<TState>(string sql, TState seed, Func<TState, Block, CancellationToken, ValueTask<TState>> step,
        ClickHouseTcpQueryOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, TState>(Replay.Once, (engine, scope) => engine.StreamBlocks(sql, seed, step, options, scope));

    public static Operation<TResult> StreamRows<TRow, TResult>(string sql, Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseTcpQueryOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, TResult>(Replay.Once, (engine, scope) => engine.StreamRows(sql, consume, options, scope));

    public static Operation<Seq<TRow>> QueryRows<TRow>(string sql, ClickHouseTcpQueryOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, Seq<TRow>>(Replay.Idempotent, (engine, scope) => engine.QueryRows<TRow>(sql, options, scope));

    public static Operation<string> Execute(string sql, ClickHouseTcpQueryOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, string>(Replay.Once, (engine, scope) => engine.Execute(sql, options, scope));
}

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
internal sealed class ClickHouseTcpInterpreter(IO<Instant> now, IClickHouseTcpClient client, bool ownsClient, bool writable, int insertBatchSize) : StoreInterpreter(now) {
    private int _disposed;

    protected override StoreCapabilities Capabilities => StoreCapabilities.None;

    private static string QueryId(string? stated)
        => string.IsNullOrWhiteSpace(stated) ? Guid.CreateVersion7().ToString("N") : stated;

    private static Fin<Unit> Unscoped<TSubject>(object operation, Option<Scope> scope)
        => Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation, Scope: scope));

    private Fin<Unit> Writable<TSubject>(object operation)
        => Fault.Unless(writable, StorageReason.AccessDenied, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation));

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Scope: scope)));

    // --- [INSERTS]

    internal Fin<Execution<ClickHouseTcpWriteReceipt>> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns, ClickHouseTcpInsertOptions? options,
        Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(InsertRows)), Unscoped<TRow>(nameof(InsertRows), scope), InsertPlan(table, columns, options))
            .Apply((_, _, plan) => Execution.Direct(Send(rows, plan, options), static receipt => receipt))
            .As();

    internal Fin<Execution<ClickHouseTcpWriteReceipt>> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options, Option<Scope> scope)
        => from _ in Writable<IColumn>(nameof(InsertColumns))
           from unscoped in Unscoped<IColumn>(nameof(InsertColumns), scope)
           from nonEmpty in Fault.Unless(columns is { Count: > 0 } && columns.All(static column => column is not null),
               StorageReason.Invalid, (Table: table, Columns: columns is null ? 0 : columns.Count))
           let expectedRows = columns[0].RowCount
           from aligned in Fault.Unless(columns.All(column => column.RowCount == expectedRows), StorageReason.Invalid, (Table: table, ExpectedRows: expectedRows))
           from plan in InsertPlan(table, toSeq(columns.Select(static column => column.Name)), options)
           select expectedRows is 0
               ? Execution.Direct(IO.pure(new ClickHouseTcpWriteReceipt([])))
               : Execution.Direct(IO.lift(() => QueryId(options?.QueryId)).Bind(id =>
                   IO.liftVAsync(env => IO.liftVAsync(() => client.InsertAsync(plan.Sql, columns,
                           ChunkOptions(options, id, plan.ChunkSize, None), env.Token).ToUnit())
                       .Map(_ => new ClickHouseTcpWriteReceipt([id]))
                       .MapFail(error => Interrupted<IColumn>(error, [], id))
                       .Uninterrupted.RunAsync(env))), static receipt => receipt);

    private Fin<(string Sql, int ChunkSize)> InsertPlan(string table, Seq<string> columns, ClickHouseTcpInsertOptions? options) {
        int chunkSize = options?.MaxRowsPerBlock ?? insertBatchSize;
        return (Fault.Unless(chunkSize > 0, StorageReason.Invalid, (Table: table, MaxRowsPerBlock: chunkSize)),
                ClickHouseTypes.FormatReference(table, qualified: true),
                columns.Traverse(static column => ClickHouseTypes.FormatReference(column, qualified: false)).As()
                    .Bind(quoted => Fault.Unless(quoted.Distinct().Count == quoted.Count, StorageReason.Invalid, (Table: table, Columns: columns)).Map(_ => quoted)))
            .Apply((_, quotedTable, quotedColumns) => (
                Sql: quotedColumns.IsEmpty
                    ? $"INSERT INTO {quotedTable} VALUES"
                    : $"INSERT INTO {quotedTable} ({string.Join(", ", quotedColumns)}) VALUES",
                ChunkSize: chunkSize))
            .As();
    }

    private static ClickHouseTcpInsertOptions ChunkOptions(ClickHouseTcpInsertOptions? options, string queryId, int chunkSize, Option<int> chunkNumber) {
        string? dedup = options?.DeduplicationToken;
        return (options ?? new ClickHouseTcpInsertOptions()) with {
            QueryId = queryId,
            MaxRowsPerBlock = chunkSize,
            DeduplicationToken = chunkNumber.Filter(_ => !string.IsNullOrEmpty(dedup))
                .Match(Some: index => string.Create(CultureInfo.InvariantCulture, $"{dedup}-{index}"), None: () => dedup),
        };
    }

    private IO<ClickHouseTcpWriteReceipt> Send<TRow>(IAsyncEnumerable<TRow> rows, (string Sql, int ChunkSize) plan,
        ClickHouseTcpInsertOptions? options) where TRow : class
        => IO.lift(() => QueryId(options?.QueryId)).Bind(baseId =>
            Effects.FoldWhileM<TRow[], Seq<string>, ClickHouseTcpWriteReceipt>(rows.Chunk(plan.ChunkSize), [],
                (acknowledged, chunk) => SendChunk(baseId, acknowledged, chunk, plan, options),
                static acknowledged => new(acknowledged), (acknowledged, error) => IO.pure<Error>(Interrupted<TRow>(error, acknowledged, None))));

    private IO<Next<Seq<string>, ClickHouseTcpWriteReceipt>> SendChunk<TRow>(string baseId, Seq<string> acknowledged, TRow[] chunk,
        (string Sql, int ChunkSize) plan, ClickHouseTcpInsertOptions? options) where TRow : class {
        Option<int> number = acknowledged.IsEmpty ? None : Some(acknowledged.Count + 1);
        string id = number.Map(suffix => string.Create(CultureInfo.InvariantCulture, $"{baseId}-{suffix}")).IfNone(baseId);
        return IO.liftVAsync(env => IO.liftVAsync(() => client.InsertRowsAsync(
                    plan.Sql, chunk, ChunkOptions(options, id, plan.ChunkSize, number), env.Token).ToUnit())
                .Map(_ => Next.Loop<Seq<string>, ClickHouseTcpWriteReceipt>(acknowledged.Add(id)))
                .MapFail(error => Interrupted<TRow>(error, acknowledged, id))
                .Uninterrupted.RunAsync(env));
    }

    private static StorageFailure Interrupted<TRow>(Error error, Seq<string> acknowledged, Option<string> attempted) {
        (Type Row, ClickHouseTcpWriteReceipt Acknowledged, Option<string> InFlight) evidence = (typeof(TRow), new(acknowledged), attempted);
        return new StorageFailure(
            attempted.IsSome ? WriteDisposition.Unknown : acknowledged.IsEmpty ? WriteDisposition.NotStarted : WriteDisposition.Partial,
            evidence,
            ClickHouseInterpreter.Faulted(evidence, error));
    }

    // --- [QUERIES]

    internal Fin<Execution<TState>> StreamBlocks<TState>(string sql, TState seed, Func<TState, Block, CancellationToken, ValueTask<TState>> step,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => Query<TState, TState>(sql, scope, token => client.StreamAsync(sql, options, token).AggregateAsync(seed, step, token));

    internal Fin<Execution<TResult>> StreamRows<TRow, TResult>(string sql, Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => Query<TRow, TResult>(sql, scope, token => consume(client.QueryAsync<TRow>(sql, options, token), token));

    internal Fin<Execution<Seq<TRow>>> QueryRows<TRow>(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => StreamRows<TRow, Seq<TRow>>(sql, static async (rows, token) => toSeq(await rows.ToArrayAsync(token).ConfigureAwait(false)), options, scope);

    internal Fin<Execution<string>> Execute(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => Query<ClickHouseTcpInterpreter, string>(sql, scope, async token => {
            string id = QueryId(options?.QueryId);
            ClickHouseTcpQueryOptions effective = options is null ? new() { QueryId = id } : options with { QueryId = id };
            await client.ExecuteAsync(sql, effective, token).ConfigureAwait(false);
            return id;
        });

    private Fin<Execution<TResult>> Query<TSubject, TResult>(string sql, Option<Scope> scope, Func<CancellationToken, ValueTask<TResult>> run)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), StorageReason.Invalid, nameof(sql)), Unscoped<TSubject>(nameof(Query), scope))
            .Apply((_, _) => Execution.Direct(IO.liftVAsync(env => run(env.Token))
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TSubject), error))))
            .As();

    // --- [CLEANUP]

    public override async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0 && ownsClient)
            await client.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }
}
