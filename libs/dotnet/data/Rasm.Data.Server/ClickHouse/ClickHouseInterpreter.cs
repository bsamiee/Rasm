using System.Collections.Generic;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.Copy;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ClickHouseDatabase {
    private readonly DataOptions _rows;

    internal ClickHouseDatabase(ClickHouseDataSource source, MappingSchema mapping, StoreSchema schema, HashMap<Type, TableLayout> layouts, int keyBatchSize, bool writable)
        => (Source, Mapping, Schema, Layouts, KeyBatchSize, Writable, _rows) = (
            source,
            mapping,
            schema,
            layouts,
            keyBatchSize,
            writable,
            new DataOptions().UseMappingSchema(mapping).UseConnectionFactory(ClickHouseTypes.Provider, _ => source.CreateConnection()));

    internal ClickHouseDataSource Source { get; }

    internal MappingSchema Mapping { get; }

    internal StoreSchema Schema { get; }

    internal HashMap<Type, TableLayout> Layouts { get; }

    internal int KeyBatchSize { get; }

    internal bool Writable { get; }

    internal IO<DataConnection> Rows => IO.lift(() => new DataConnection(_rows));

    internal IO<DataConnection> Reconciliation
        => IO.lift(() => new DataConnection(_rows.UseConnectionFactory(ClickHouseTypes.Provider,
            _ => new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true, SessionId = null }))));
}

internal sealed class ClickHouseBatch(DataConnection connection) {
    private readonly Atom<Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>> _pending =
        Atom(Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows) where TRow : class => _pending.SwapIO(held => held.Add((typeof(TRow), rows.AsEnumerable(), Copy<TRow>))).Map(_ => IO.pure((long)rows.Count));

    internal IO<Seq<long>> Flush()
        => toSeq(_pending.Value.GroupBy(static entry => entry.Row))
            .MapM(static entries => entries.First().Copy(entries.SelectMany(static entry => entry.Items)));

    private IO<long> Copy<TRow>(IEnumerable<object> items) where TRow : class
        => ClickHouseInterpreter.Copy(Rows, items.Cast<TRow>()).MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error));
}

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseDatabase database, Option<ClickHouseBatch> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Batch | StoreCapabilities.Rows | StoreCapabilities.StreamRows
        | (database.Writable ? StoreCapabilities.MutateRows | StoreCapabilities.StreamInserts : StoreCapabilities.None);

    public override async ValueTask DisposeAsync() {
        await batch.Match(Some: static _ => ValueTask.CompletedTask, None: database.Source.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    private IO<IO<TResult>> Run<TResult>(Type subject, Func<DataConnection, IO<TResult>> body)
        => batch.Match(
            Some: held => IO.pure(body(held.Rows).MapFail(error => Faulted(subject, error))),
            None: () => database.Rows.Using(body).MapFail(error => Faulted(subject, error)).Map(IO.pure));

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => database.Rows.Using(connection => {
                ClickHouseBatch pending = new(connection);
                return from read in IO.lift(() => plan(new ClickHouseInterpreter(Now, database, pending))).Flatten()
                       from copied in pending.Flush()
                       from value in read
                       select value;
            })
                .MapFail(static error => Faulted(typeof(ClickHouseAddress), error)),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Scope: scope))),
        };

    private Fin<Unit> Unbatched<TRow>(object change, Option<Scope> scope)
        => Fault.Unless(batch.IsNone && scope.IsNone, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change, Scope: scope));

    private Fin<Unit> Writable<TRow>(object change)
        => Fault.Unless(database.Writable, DataReason.AccessDenied, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change));

    // --- [TABLES]

    internal Fin<IO<IO<Unit>>> Optimize<T>(OptimizeMode mode, Option<Scope> scope) where T : class
        => (Writable<T>(mode), Unbatched<T>(mode, scope)).Apply((_, _) => Run(typeof(T), rows => {
            string table = rows.GetTable<T>().GetTableName();
            string statement = mode switch {
                OptimizeMode.Merge => $"OPTIMIZE TABLE {table}",
                OptimizeMode.Final => $"OPTIMIZE TABLE {table} FINAL",
            };
            return IO.liftAsync(env => rows.ExecuteAsync(statement, env.Token)).Map(static _ => unit);
        })).As();

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => (Writable<StoreSchema>(mode), Unbatched<StoreSchema>(mode, None)).Apply((_, _) => database.Reconciliation
            .Using(session => ClickHouseSchema.Reconcile(database, session, mode))
            .MapFail(static error => Faulted(typeof(StoreSchema), error))
            .Map(IO.pure)).As();

    internal Fin<IO<IO<TResult>>> Export<TResult>(string query, Func<Stream, CancellationToken, ValueTask<TResult>> consume, QueryOptions? options, Option<Scope> scope)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(query), DataReason.Invalid, nameof(query)), Unbatched<TResult>(nameof(Export), scope))
            .Apply((_, _) => IO.liftAsync(env => database.Source.GetClient().ExecuteRawResultAsync(query, options, env.Token))
                .Using(raw => IO.liftAsync(raw.ReadDecompressedStreamAsync).Bind(stream => IO.liftVAsync(env => consume(stream, env.Token))),
                    static raw => IO.lift(raw.Dispose))
                .MapFail(static error => Faulted(typeof(TResult), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<Unit>>> Import<TRow>(string format, IO<Stream> source, Seq<ColumnRef<TRow>> columns, QueryOptions? options, Option<Scope> scope) where TRow : class {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return (Writable<TRow>(nameof(Import)), Unbatched<TRow>(nameof(Import), scope),
                Fault.Unless(format.Length > 0 && format.All(static character => char.IsAsciiLetterOrDigit(character) || character is '_'), DataReason.Invalid, nameof(format)),
                columns.Traverse(column => entity.Described(column.MemberName).Map(static held => ClickHouseTypes.Quoted(held.ColumnName))).As())
            .Apply((_, _, _, selected) => Run(typeof(TRow), rows => {
                string listed = selected.IsEmpty ? "" : $"({string.Join(", ", selected)})";
                string query = $"INSERT INTO {rows.GetTable<TRow>().GetTableName()} {listed} FORMAT {format}";
                return IO.liftAsync(env => database.Source.GetClient().PostStreamAsync(query,
                        (destination, token) => source.Using(stream => IO.liftAsync(() => stream.CopyToAsync(destination, token).ToUnit())).RunAsync(token).AsTask(),
                        isCompressed: false, token: env.Token, queryOptions: options))
                    .Using(static _ => IO.pure(unit), static response => IO.lift(response.Dispose));
            }))
            .As();
    }

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(database.Mapping, where, order, limit).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope) => Run(typeof(TResult), SqlTables.Query(build));

    protected override Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => Run(typeof(TRow), SqlTables.Query(build, consume));

    protected override Fin<IO<IO<long>>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope)
        => (Writable<TRow>(nameof(CopyRows)), Unbatched<TRow>(nameof(CopyRows), scope))
            .Apply((_, _) => Run(typeof(TRow), db => SqlTables.Copy(db, rows))).As();

    // --- [WRITES]

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Writable<TRow>(mode).Bind(_ => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => Inserted(rows),
            WriteMode.Upsert or WriteMode.Merge => Keys<TRow>(mode).Map(_ => Inserted(rows)),
            WriteMode.Update or WriteMode.Delete => from allowed in Unbatched<TRow>(mode, scope)
                                                    from keys in Keys<TRow>(mode)
                                                    select rows.IsEmpty
                                                        ? IO.pure(IO.pure(0L))
                                                        : Run(typeof(TRow), db => Keyed(db, mode, keys, rows)),
        });

    private Fin<Seq<ColumnDescriptor>> Keys<TRow>(WriteMode mode) where TRow : class {
        Option<Seq<string>> replacing = database.Layouts.Find(typeof(TRow)).Bind(static layout => layout.ReplacementKey);
        return from supported in Fault.Unless(mode is WriteMode.Delete || replacing.IsSome, DataReason.Unsupported,
                   (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Mode: mode))
               let keys = database.Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey
               let names = keys.Map(static key => key.ColumnName)
               from keyed in Fault.Unless(
                   !keys.IsEmpty && (mode is WriteMode.Delete || replacing.Exists(order => toHashSet(order) == toHashSet(names))),
                   DataReason.Invalid,
                   (Row: typeof(TRow), Mode: mode, Keys: names, Order: replacing))
               select keys;
    }

    internal static IO<long> Copy<TRow>(DataConnection connection, IEnumerable<TRow> rows) where TRow : class
        => IO.liftAsync(env => connection.BulkCopyAsync(rows, env.Token)).Map(static copied => copied.RowsCopied);

    private IO<IO<long>> Inserted<TRow>(Seq<TRow> rows) where TRow : class
        => rows.IsEmpty
            ? IO.pure(IO.pure(0L))
            : batch.Match(Some: held => held.Insert(rows), None: () => Run(typeof(TRow), db => Copy(db, rows.AsEnumerable())));

    private IO<long> Keyed<TRow>(DataConnection db, WriteMode mode, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class {
        Seq<object?> Key(TRow row)
            => keys.Map(column => column.GetProviderValue(row) switch {
                byte[] bytes => toSeq(bytes),
                ImmutableArray<byte> bytes => bytes.IsDefault ? Seq<byte>() : toSeq(bytes),
                ReadOnlyMemory<byte> memory => toSeq(memory.ToArray()),
                Memory<byte> memory => toSeq(memory.ToArray()),
                var value => value,
            }).Strict();

        IO<long> Apply((TRow Row, Seq<object?> Key)[] chunk) {
            TRow[] candidates = [.. chunk.Select(static pair => pair.Row)];
            ITable<TRow> table = db.GetTable<TRow>();
            IQueryable<TRow> held = (mode is WriteMode.Delete ? table : table.AsClickHouse().FinalHint()).Where(row => Enumerable.Contains(candidates, row));
            return mode is WriteMode.Delete
                ? Deleted(held)
                : from found in IO.liftAsync(env => held.ToArrayAsync(env.Token))
                  let existing = toHashSet(found.Select(Key))
                  let kept = toSeq(chunk).Filter(pair => existing.Contains(pair.Key)).Map(static pair => pair.Row).Strict()
                  from count in kept.IsEmpty ? IO.pure(0L) : Copy(db, kept.AsEnumerable())
                  select count;
        }

        return toSeq(rows.Rev().Map(row => (Row: row, Key: Key(row))).DistinctBy(static pair => pair.Key).Reverse().Chunk(database.KeyBatchSize))
            .MapM(Apply)
            .Map(static counts => counts.Sum(static count => count));
    }

    // --- [MUTATIONS]

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => (Writable<TRow>(nameof(UpdateRows)), Unbatched<TRow>(nameof(UpdateRows), scope), SqlTables.Update(database.Mapping, where, updates), where.Predicate(database.Mapping))
            .Apply((_, _, update, predicate) => updates.IsEmpty
                ? IO.pure(IO.pure(0L))
                : Run(typeof(TRow), db => Counted(db.GetTable<TRow>().Where(predicate), update(db).Map(static _ => unit))))
            .As();

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => (Writable<TRow>(nameof(DeleteRows)), Unbatched<TRow>(nameof(DeleteRows), scope), where.Predicate(database.Mapping))
            .Apply((_, _, predicate) => Run(typeof(TRow), db => Deleted(db.GetTable<TRow>().Where(predicate))))
            .As();

    private static IO<long> Deleted<TRow>(IQueryable<TRow> held) where TRow : class => Counted(held, IO.liftAsync(env => held.DeleteAsync(env.Token)).Map(static _ => unit));

    private static IO<long> Counted<TRow>(IQueryable<TRow> held, IO<Unit> mutation) where TRow : class
        => from count in IO.liftAsync(env => held.LongCountAsync(env.Token))
           from applied in when(count > 0, mutation).As()
           select count;

    // --- [FAULTS]

    internal static Error Faulted(Type subject, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf switch {
            Fault<DataReason> => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(DataReason.Unavailable, subject, inner: leaf),
            _ => leaf.Exception.Bind(Classified).Map<Error>(held => Fault.Of(held.Reason, subject, held.Row, leaf)).IfNone(leaf),
        })).As());

    private static Option<(DataReason Reason, Option<int> Row)> Classified(Exception thrown)
        => thrown switch {
            ClickHouseServerException { ErrorCode: var code } => ((ClickHouseErrorCode)code switch {
                ClickHouseErrorCode.UnknownTable or ClickHouseErrorCode.TableIsDropped or ClickHouseErrorCode.UnknownDatabase or ClickHouseErrorCode.NoSuchColumnInTable
                    or ClickHouseErrorCode.UnknownIdentifier => DataReason.SchemaBlocked,
                ClickHouseErrorCode.AccessDenied or ClickHouseErrorCode.AuthenticationFailed or ClickHouseErrorCode.UnknownUser or ClickHouseErrorCode.WrongPassword
                    or ClickHouseErrorCode.RequiredPassword or ClickHouseErrorCode.IpAddressNotAllowed or ClickHouseErrorCode.ReadOnly => DataReason.AccessDenied,
                ClickHouseErrorCode.TooManySimultaneousQueries or ClickHouseErrorCode.TooManyParts or ClickHouseErrorCode.ServerOverloaded => DataReason.Throttled,
                ClickHouseErrorCode.MemoryLimitExceeded or ClickHouseErrorCode.TimeoutExceeded or ClickHouseErrorCode.TooSlow or ClickHouseErrorCode.SocketTimeout
                    or ClickHouseErrorCode.NetworkError or ClickHouseErrorCode.NoFreeConnection or ClickHouseErrorCode.AllConnectionTriesFailed
                    or ClickHouseErrorCode.Aborted or ClickHouseErrorCode.TableIsReadOnly or ClickHouseErrorCode.SessionNotFound or ClickHouseErrorCode.SessionIsLocked
                    or ClickHouseErrorCode.QueryWasCancelled or ClickHouseErrorCode.KeeperException => DataReason.Unavailable,
                ClickHouseErrorCode.TableAlreadyExists or ClickHouseErrorCode.DatabaseAlreadyExists => DataReason.Taken,
                ClickHouseErrorCode.NotImplemented or ClickHouseErrorCode.UnsupportedMethod => DataReason.Unsupported,
                _ => DataReason.Invalid,
            }, Option<int>.None),
            ClickHouseBulkCopySerializationException { RowIndex: var row } => (DataReason.Invalid, Some(row)),
            HttpRequestException or TimeoutException => (DataReason.Unavailable, Option<int>.None),
            LinqToDB.Common.LinqToDBConvertException => (DataReason.Corrupt, Option<int>.None),
            LinqToDBException => Optional(thrown.InnerException).Bind(Classified) || Some((Reason: DataReason.Invalid, Row: Option<int>.None)),
            _ => Optional(thrown.InnerException).Bind(Classified),
        };
}
