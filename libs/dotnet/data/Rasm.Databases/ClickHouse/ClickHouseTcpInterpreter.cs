using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using ClickHouse.Driver.Tcp;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [SERVICES]   ---------------------------------------------------------------------

#pragma warning disable CHTCP0001
[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
internal sealed class ClickHouseTcpInterpreter(IO<Instant> now, IClickHouseTcpClient client, bool ownsClient, bool writable, int insertBatchSize) : StoreInterpreter(now) {
    private int _disposed;

    protected override StoreCapabilities Capabilities => StoreCapabilities.None;

    public override async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0 && ownsClient)
            await client.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Scope: scope)));

    private static Fin<Unit> Unscoped<TSubject>(object operation, Option<Scope> scope)
        => Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation, Scope: scope));

    private Fin<Unit> Writable<TSubject>(object operation)
        => Fault.Unless(writable, StorageReason.AccessDenied, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation));

    private Fin<(string Sql, int ChunkSize)> InsertPlan(string table, Seq<string> columns, ClickHouseTcpInsertOptions? options) {
        int chunkSize = options?.MaxRowsPerBlock ?? insertBatchSize;
        return (Fault.Unless(chunkSize > 0, StorageReason.Invalid, (Table: table, MaxRowsPerBlock: chunkSize)),
                ClickHouseTypes.FormatTableReference(table),
                columns.Traverse(ClickHouseTypes.FormatColumnReference).As()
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
        string? scopedDedup = string.IsNullOrEmpty(dedup)
            ? dedup
            : chunkNumber.Match(Some: index => string.Create(CultureInfo.InvariantCulture, $"{dedup}-{index}"), None: () => dedup);
        return options is null
            ? new ClickHouseTcpInsertOptions { QueryId = queryId, MaxRowsPerBlock = chunkSize }
            : options with { QueryId = queryId, MaxRowsPerBlock = chunkSize, DeduplicationToken = scopedDedup };
    }

    internal Fin<IO<IO<ClickHouseTcpWriteReceipt>>> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns, ClickHouseTcpInsertOptions? options,
        Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(InsertRows)), Unscoped<TRow>(nameof(InsertRows), scope), InsertPlan(table, columns, options))
            .Apply((_, _, plan) => IO.token.Bind(token =>
                    IO.lift(() => rows.Chunk(plan.ChunkSize).GetAsyncEnumerator(token)).Using(chunks => Send(chunks, plan, options, token)))
                .Map(IO.pure))
            .As();

    private IO<ClickHouseTcpWriteReceipt> Send<TRow>(IAsyncEnumerator<TRow[]> chunks, (string Sql, int ChunkSize) plan,
        ClickHouseTcpInsertOptions? options, CancellationToken token) where TRow : class {
        string baseId = QueryId(options?.QueryId);
        return Monad.recur(Seq<string>(), acknowledged =>
                IO.liftVAsync(() => token.IsCancellationRequested ? ValueTask.FromCanceled<bool>(token) : chunks.MoveNextAsync())
                    .MapFail(error => Interrupted(error, acknowledged, None))
                    .Bind(next => next ? Sent(acknowledged) : IO.pure(Next.Done<Seq<string>, ClickHouseTcpWriteReceipt>(new(acknowledged)))))
            .Uninterrupted;

        IO<Next<Seq<string>, ClickHouseTcpWriteReceipt>> Sent(Seq<string> acknowledged) {
            Option<int> number = acknowledged.IsEmpty ? None : Some(acknowledged.Count + 1);
            string id = number.Map(suffix => string.Create(CultureInfo.InvariantCulture, $"{baseId}-{suffix}")).IfNone(baseId);
            return IO.liftVAsync(async () => {
                await client.InsertRowsAsync(plan.Sql, chunks.Current, ChunkOptions(options, id, plan.ChunkSize, number), token).ConfigureAwait(false);
                return Next.Loop<Seq<string>, ClickHouseTcpWriteReceipt>(acknowledged.Add(id));
            })
                .MapFail(error => Interrupted(error, acknowledged, id));
        }

        Error Interrupted(Error error, Seq<string> acknowledged, Option<string> attempted) {
            (Type Row, ClickHouseTcpWriteReceipt Acknowledged, Option<string> InFlight) subject = (typeof(TRow), new(acknowledged), attempted);
            return StorageReason.IsCancelled(error)
                ? Error.Many(Seq(error, Fault.Of(StorageReason.Unavailable, subject)))
                : Error.Many(ClickHouseInterpreter.Faulted(subject, error).FoldM(leaf => Seq<Error>(leaf switch {
                    Fault<StorageReason> known => known with { Subject = subject },
                    _ => Fault.Of(attempted.IsSome ? StorageReason.Unavailable : StorageReason.Unreadable, subject, inner: leaf),
                })).As());
        }
    }

    internal Fin<IO<IO<ClickHouseTcpWriteReceipt>>> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options, Option<Scope> scope)
        => from _ in Writable<IColumn>(nameof(InsertColumns))
           from unscoped in Unscoped<IColumn>(nameof(InsertColumns), scope)
           from nonEmpty in Fault.Unless(columns is { Count: > 0 } && columns.All(static column => column is not null),
               StorageReason.Invalid, (Table: table, Columns: columns is null ? 0 : columns.Count))
           let expectedRows = columns[0].RowCount
           from aligned in Fault.Unless(columns.All(column => column.RowCount == expectedRows), StorageReason.Invalid, (Table: table, ExpectedRows: expectedRows))
           from plan in InsertPlan(table, toSeq(columns.Select(static column => column.Name)), options)
           select expectedRows is 0
               ? IO.pure(IO.pure(new ClickHouseTcpWriteReceipt([])))
               : IO.liftAsync(async env => {
                   string id = QueryId(options?.QueryId);
                   await client.InsertAsync(plan.Sql, columns, ChunkOptions(options, id, plan.ChunkSize, None), env.Token).ConfigureAwait(false);
                   return new ClickHouseTcpWriteReceipt([id]);
               })
                   .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(IColumn), error))
                   .Map(IO.pure);

    private Fin<IO<IO<TResult>>> Query<TSubject, TResult>(string sql, Option<Scope> scope, Func<CancellationToken, ValueTask<TResult>> run)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), StorageReason.Invalid, nameof(sql)), Unscoped<TSubject>(nameof(Query), scope))
            .Apply((_, _) => IO.liftVAsync(env => run(env.Token))
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TSubject), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<TState>>> StreamBlocks<TState>(string sql, TState seed, Func<TState, Block, CancellationToken, ValueTask<TState>> step,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => Query<TState, TState>(sql, scope, token => client.StreamAsync(sql, options, token).AggregateAsync(seed, step, token));

    internal Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(string sql, Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => Query<TRow, TResult>(sql, scope, token => consume(client.QueryAsync<TRow>(sql, options, token), token));

    internal Fin<IO<IO<Seq<TRow>>>> QueryRows<TRow>(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => StreamRows<TRow, Seq<TRow>>(sql, static async (rows, token) => toSeq(await rows.ToArrayAsync(token).ConfigureAwait(false)), options, scope);

    internal Fin<IO<IO<string>>> Execute(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => Query<ClickHouseTcpInterpreter, string>(sql, scope, async token => {
            string id = QueryId(options?.QueryId);
            ClickHouseTcpQueryOptions effective = options is null ? new() { QueryId = id } : options with { QueryId = id };
            await client.ExecuteAsync(sql, effective, token).ConfigureAwait(false);
            return id;
        });

    private static string QueryId(string? stated)
        => string.IsNullOrWhiteSpace(stated) ? Guid.CreateVersion7().ToString("N") : stated;
}
#pragma warning restore CHTCP0001
