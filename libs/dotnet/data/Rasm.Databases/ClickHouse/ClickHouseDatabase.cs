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

file sealed class CommandOptionsInterceptor(Option<string> queryId, Option<int> mutationsSync) : CommandInterceptor {
    public override DbCommand CommandInitialized(CommandEventData eventData, DbCommand command) {
        _ = Optional(command as ClickHouseCommand).Iter(ch => {
            _ = queryId.Iter(id => ch.QueryId = id);
            _ = mutationsSync.Iter(sync => ch.CustomSettings["mutations_sync"] = sync);
        });

        return command;
    }
}

internal sealed class ClickHouseDatabase : IAsyncDisposable {
    private readonly DataOptions _rows;
    private readonly bool _ownsSource;
    private int _disposed;

    internal ClickHouseDatabase(ClickHouseDataSource source, bool ownsSource, MappingSchema mapping, StoreSchema schema, HashMap<Type, TableLayout> layouts,
        int keyBatchSize, int insertBatchSize, bool writable)
        => (Source, _ownsSource, Mapping, Schema, Layouts, KeyBatchSize, InsertBatchSize, Writable, _rows) = (
            source,
            ownsSource,
            mapping,
            schema,
            layouts,
            keyBatchSize,
            insertBatchSize,
            writable,
            new DataOptions().UseMappingSchema(mapping).UseConnectionFactory(ClickHouseTypes.Provider, _ => source.CreateConnection()));

    internal ClickHouseDataSource Source { get; }

    internal MappingSchema Mapping { get; }

    internal StoreSchema Schema { get; }

    internal HashMap<Type, TableLayout> Layouts { get; }

    internal int KeyBatchSize { get; }

    internal int InsertBatchSize { get; }

    internal bool Writable { get; }

    internal IO<DataConnection> Rows => IO.lift(() => new DataConnection(_rows));

    internal IO<DataConnection> Reconciliation
        => IO.lift(() => new DataConnection(_rows.UseConnectionFactory(ClickHouseTypes.Provider,
            _ => new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true, SessionId = null }))));

    internal IO<DataConnection> RowsWith(Option<string> queryId = default, Option<int> mutationsSync = default)
        => queryId.IsNone && mutationsSync.IsNone
            ? Rows
            : IO.lift(() => {
                DataConnection connection = new(_rows);
                connection.AddInterceptor(new CommandOptionsInterceptor(queryId, mutationsSync));
                return connection;
            });

    internal Fin<Func<IEnumerable<TRow>, IO<long>>> CopyRows<TRow>() where TRow : class
        => Insertion<TRow>().Map<Func<IEnumerable<TRow>, IO<long>>>(insert => rows =>
            IO.lift(static () => Guid.CreateVersion7().ToString("N")).Bind(queryId =>
                IO.liftVAsync(env => IO.liftAsync(() => insert(rows, queryId, env.Token))
                    .MapFail(error => Interrupted<TRow>(error, queryId, 0L, WriteDisposition.Unknown)).Uninterrupted.RunAsync(env))));

    internal Fin<IO<long>> CopyStream<TRow>(IAsyncEnumerable<TRow> rows) where TRow : class
        => Insertion<TRow>().Map(insert => IO.lift(static () => Guid.CreateVersion7().ToString("N")).Bind(queryId =>
            Effects.FoldWhileM<TRow[], (long Rows, int Blocks), long>(rows.Chunk(InsertBatchSize), (0L, 0), (held, chunk) => {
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
        ColumnDescriptor[] writable = [.. entity.Columns.Where(static column => !column.SkipOnInsert)];
        return from table in ClickHouseTypes.TableName(entity)
               from columns in toSeq(writable).Traverse(static column => ClickHouseTypes.ValidateIdentifier(column.ColumnName)).As()
               from nonEmpty in Fault.Unless(writable.Length > 0, StorageReason.Invalid, (Row: typeof(TRow), Columns: columns))
               select Prepared(table, [.. columns]);

        Func<IEnumerable<TRow>, string, CancellationToken, Task<long>> Prepared(string table, string[] fields)
            => (rows, queryId, token) => Source.GetClient().InsertBinaryAsync(table, fields,
                rows.Select(row => writable.Select(column => column.GetProviderValue(row)).ToArray()),
                new InsertOptions { BatchSize = InsertBatchSize, QueryId = queryId }, token);
    }

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0 && _ownsSource
            ? Source.DisposeAsync()
            : ValueTask.CompletedTask;
}

internal sealed class ClickHouseBatch(DataConnection connection) {
    private sealed record InsertGroup(Type Row, Seq<IEnumerable<object>> Inputs, Func<IEnumerable<object>, IO<long>> Copy);

    private readonly Atom<Seq<InsertGroup>> _pending = Atom(Seq<InsertGroup>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows, Func<IEnumerable<TRow>, IO<long>> copy) where TRow : class {
        InsertGroup NewGroup() => new(typeof(TRow), Seq<IEnumerable<object>>(rows.AsEnumerable()), items => copy(items.Cast<TRow>()));

        return _pending.SwapIO(held => held.Head.Match(
                Some: first => first.Row == typeof(TRow)
                    ? (first with { Inputs = first.Inputs.Add(rows.AsEnumerable()) }).Cons(held.Tail)
                    : NewGroup().Cons(held),
                None: () => Seq(NewGroup())))
            .Map(_ => IO.pure((long)rows.Count));
    }

    internal IO<Seq<object>> Flush()
        => _pending.ValueIO.Bind(pending => pending.Rev().FoldM(Seq<object>(), (sent, group) =>
            group.Copy(group.Inputs.SelectMany(static rows => rows))
                .Map(count => sent.Add((group.Row, count)))
                .MapFail(error => new StorageFailure(WriteDisposition.Unknown, (Acknowledged: sent, Attempted: group.Row), error))));
}
