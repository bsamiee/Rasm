using System.Collections.Generic;
using System.Data.Common;
using System.Globalization;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Interceptors;
using LinqToDB.Mapping;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class CommandOptionsInterceptor(Option<string> queryId, Option<ClickHouseMutationMode> mode) : CommandInterceptor {
    public override DbCommand CommandInitialized(CommandEventData eventData, DbCommand command) {
        _ = Optional(command as ClickHouseCommand).Iter(ch => {
            _ = queryId.Iter(id => ch.QueryId = id);
            _ = mode.Iter(sync => ch.CustomSettings["mutations_sync"] = (int)sync);
        });

        return command;
    }
}

internal sealed class ClickHouseDatabase(ClickHouseDataSource source, bool ownsSource, MappingSchema mapping, StoreSchema schema,
    HashMap<Type, TableLayout> layouts, int keyBatchSize, int insertBatchSize, bool writable) : IAsyncDisposable {
    private readonly DataOptions _rows = new DataOptions().UseMappingSchema(mapping).UseConnectionFactory(ClickHouseTypes.Provider, _ => source.CreateConnection());
    private int _disposed;

    internal ClickHouseDataSource Source { get; } = source;

    internal MappingSchema Mapping { get; } = mapping;

    internal StoreSchema Schema { get; } = schema;

    internal HashMap<Type, TableLayout> Layouts { get; } = layouts;

    internal int KeyBatchSize { get; } = keyBatchSize;

    internal bool Writable { get; } = writable;

    internal IO<DataConnection> Rows(Option<string> queryId = default, Option<ClickHouseMutationMode> mode = default)
        => IO.lift(() => new DataConnection(queryId.IsNone && mode.IsNone
            ? _rows
            : _rows.UseInterceptor(new CommandOptionsInterceptor(queryId, mode))));

    internal IO<DataConnection> Reconciliation
        => IO.lift(() => new DataConnection(_rows.UseConnectionFactory(ClickHouseTypes.Provider,
            _ => new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true, SessionId = null }))));

    internal Fin<Func<IEnumerable<TRow>, IO<long>>> CopyRows<TRow>() where TRow : class
        => Insertion<TRow>().Map<Func<IEnumerable<TRow>, IO<long>>>(insert => rows =>
            IO.lift(static () => Guid.CreateVersion7().ToString("N")).Bind(queryId =>
                IO.liftVAsync(env => IO.liftAsync(() => insert(rows, queryId, env.Token))
                    .MapFail(error => Interrupted<TRow>(error, queryId, 0L, WriteDisposition.Unknown)).Uninterrupted.RunAsync(env))));

    internal Fin<IO<long>> CopyStream<TRow>(IAsyncEnumerable<TRow> rows) where TRow : class
        => Insertion<TRow>().Map(insert => IO.lift(static () => Guid.CreateVersion7().ToString("N")).Bind(queryId =>
            Effects.FoldWhileM<TRow[], (long Rows, int Blocks), long>(rows.Chunk(insertBatchSize), (0L, 0), (held, chunk) => {
                string id = string.Create(CultureInfo.InvariantCulture, $"{queryId}-{held.Blocks + 1}");
                return IO.liftVAsync(env => IO.liftAsync(() => insert(chunk, id, env.Token))
                    .Map(count => Next.Loop<(long Rows, int Blocks), long>((held.Rows + count, held.Blocks + 1)))
                    .MapFail(error => Interrupted<TRow>(error, id, held.Rows, WriteDisposition.Unknown))
                    .Uninterrupted.RunAsync(env));
            }, static held => held.Rows, (held, error) => IO.pure<Error>(Interrupted<TRow>(error, queryId, held.Rows,
                held.Blocks is 0 ? WriteDisposition.NotStarted : WriteDisposition.Partial)))));

    private static StorageFailure Interrupted<TRow>(Error error, string queryId, long acknowledged, WriteDisposition disposition)
        => new(disposition, (Row: typeof(TRow), QueryIdPrefix: queryId, AcknowledgedRows: acknowledged),
            ClickHouseInterpreter.Faulted(typeof(TRow), error));

    private Fin<Func<IEnumerable<TRow>, string, CancellationToken, Task<long>>> Insertion<TRow>() where TRow : class {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        ColumnDescriptor[] columns = [.. entity.Columns.Where(static column => !column.SkipOnInsert)];
        return from table in ClickHouseTypes.TableName(entity)
               from names in toSeq(columns).Traverse(static column => ClickHouseTypes.ValidateIdentifier(column.ColumnName)).As()
               from nonEmpty in Fault.Unless(!names.IsEmpty, StorageReason.Invalid, (Row: typeof(TRow), Columns: names))
               select Prepared(table, [.. names]);

        Func<IEnumerable<TRow>, string, CancellationToken, Task<long>> Prepared(string table, string[] fields)
            => (rows, queryId, token) => Source.GetClient().InsertBinaryAsync(table, fields,
                rows.Select(row => columns.Select(column => column.GetProviderValue(row)).ToArray()),
                new InsertOptions { BatchSize = insertBatchSize, QueryId = queryId }, token);
    }

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0 && ownsSource
            ? Source.DisposeAsync()
            : ValueTask.CompletedTask;
}

internal sealed class ClickHouseBatch(DataConnection connection) {
    private sealed record InsertGroup(Type Row, Seq<IEnumerable<object>> Inputs, Func<IEnumerable<object>, IO<long>> Copy);

    private readonly Atom<Seq<InsertGroup>> _pending = Atom(Seq<InsertGroup>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows, Func<IEnumerable<TRow>, IO<long>> copy) where TRow : class
        => _pending.SwapIO(held => held.Head.Filter(static first => first.Row == typeof(TRow)).Match(
                Some: first => (first with { Inputs = first.Inputs.Add(rows.AsEnumerable()) }).Cons(held.Tail),
                None: () => new InsertGroup(typeof(TRow), [rows.AsEnumerable()], items => copy(items.Cast<TRow>())).Cons(held)))
            .Map(_ => IO.pure((long)rows.Count));

    internal IO<Seq<object>> Flush()
        => _pending.ValueIO.Bind(pending => pending.Rev().FoldM(Seq<object>(), (sent, group) =>
            group.Copy(group.Inputs.SelectMany(static rows => rows))
                .Map(count => sent.Add((group.Row, count)))
                .MapFail(error => new StorageFailure(WriteDisposition.Unknown, (Acknowledged: sent, Attempted: group.Row), error))));
}
