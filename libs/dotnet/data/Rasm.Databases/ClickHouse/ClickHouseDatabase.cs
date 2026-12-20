using System.Collections.Generic;
using System.Data.Common;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Interceptors;
using LinqToDB.Mapping;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [SERVICES] ------------------------------------------------------------------------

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

    internal IO<DataConnection> RowsWith(Option<string> queryId = default, Option<int> mutationsSync = default)
        => queryId.IsNone && mutationsSync.IsNone
            ? Rows
            : IO.lift(() => {
                DataConnection connection = new(_rows);
                connection.AddInterceptor(new CommandOptionsInterceptor(queryId, mutationsSync));
                return connection;
            });

    internal IO<DataConnection> Reconciliation
        => IO.lift(() => new DataConnection(_rows.UseConnectionFactory(ClickHouseTypes.Provider,
            _ => new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true, SessionId = null }))));

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0 && _ownsSource
            ? Source.DisposeAsync()
            : ValueTask.CompletedTask;

    internal IO<long> CopyRows<TRow>(IEnumerable<TRow> rows) where TRow : class
        => IO.lift(Insertion<TRow>())
            .Bind(insert => IO.liftAsync(env => insert(rows, env.Token)));

    internal IO<long> CopyStream<TRow>(IAsyncEnumerable<TRow> rows) where TRow : class
        => IO.lift(Insertion<TRow>())
            .Bind(insert => IO.liftVAsync(env => rows.Chunk(InsertBatchSize)
                .AggregateAsync(0L, async (count, chunk, token) => count + await insert(chunk, token).ConfigureAwait(false), env.Token)));

    private Fin<Func<IEnumerable<TRow>, CancellationToken, Task<long>>> Insertion<TRow>() where TRow : class {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        ColumnDescriptor[] writable = [.. entity.Columns.Where(static column => !column.SkipOnInsert)];
        return from table in ClickHouseTypes.TableName(entity)
               from columns in toSeq(writable).Traverse(static column => ClickHouseTypes.ValidateIdentifier(column.ColumnName)).As()
               from nonEmpty in Fault.Unless(writable.Length > 0, StorageReason.Invalid, (Row: typeof(TRow), Columns: columns))
               select Prepared(table, [.. columns]);

        Func<IEnumerable<TRow>, CancellationToken, Task<long>> Prepared(string table, string[] fields) {
            InsertOptions options = new() { BatchSize = InsertBatchSize };
            return (rows, token) => Source.GetClient().InsertBinaryAsync(
                table, fields, rows.Select(row => writable.Select(column => column.GetProviderValue(row)).ToArray()), options, token);
        }
    }
}

internal sealed class ClickHouseBatch(ClickHouseDatabase database, DataConnection connection) {
    private readonly Atom<Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>> _pending =
        Atom(Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows) where TRow : class => _pending.SwapIO(held => held.Add((typeof(TRow), rows.AsEnumerable(), Copy<TRow>))).Map(_ => IO.pure((long)rows.Count));

    internal IO<Unit> Flush()
        => _pending.ValueIO.Bind(static pending => toSeq(pending.GroupBy(static entry => entry.Row))
            .IterM(static entries => entries.First().Copy(entries.SelectMany(static entry => entry.Items)).Map(static _ => unit)));

    private IO<long> Copy<TRow>(IEnumerable<object> items) where TRow : class
        => database.CopyRows(items.Cast<TRow>()).MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error));
}
