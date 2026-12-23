using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using ClickHouse.Driver.Tcp;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;

namespace Rasm.Databases.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

#pragma warning disable CHTCP0001
[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public readonly union ClickHouseTcpSource(string, ClickHouseTcpClientOptions, ClickHouseTcpClient, ClickHouseTcpDataSource);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpWriteReceipt(Seq<string> QueryIds);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpAddress(ClickHouseTcpSource Source) : StoreAddress, IHostedStoreAddress {
    internal Option<ILoggerFactory> Loggers { get; init; }

    public int InsertBatchSize { get; init; } = 50_000;

    TelemetryPlan IHostedStoreAddress.Telemetry => new(TraceSources: [ClickHouseTcpDiagnostics.ActivitySourceName]);

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with { Loggers = Optional(provider.GetService<ILoggerFactory>()) };

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, Seq<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertRows(table, rows.AsEnumerable().ToAsyncEnumerable(), columns, options, scope));

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertRows(table, rows, columns, options, scope));

    public static Operation<ClickHouseTcpWriteReceipt> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertColumns(table, columns, options, scope));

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
            };

        return from valid in IO.lift(Fault.Unless(InsertBatchSize > 0, StorageReason.Invalid, (Address: typeof(ClickHouseTcpAddress), InsertBatchSize)))
               from opened in Open().MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseTcpAddress), error))
               select (StoreInterpreter)new ClickHouseTcpInterpreter(now, opened.Source, opened.Owned, opened.Writable, InsertBatchSize);
    }
}
#pragma warning restore CHTCP0001
