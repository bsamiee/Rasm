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

    internal ClickHouseDatabase(ClickHouseDataSource source, MappingSchema mapping, StoreSchema schema, HashMap<Type, TableLayout> layouts, int keyBatchSize)
        => (Source, Mapping, Schema, Layouts, KeyBatchSize, _rows) = (
            source,
            mapping,
            schema,
            layouts,
            keyBatchSize,
            new DataOptions().UseMappingSchema(mapping).UseConnectionFactory(ClickHouseTypes.Provider, _ => source.CreateConnection()));

    internal ClickHouseDataSource Source { get; }

    internal MappingSchema Mapping { get; }

    internal StoreSchema Schema { get; }

    internal HashMap<Type, TableLayout> Layouts { get; }

    internal int KeyBatchSize { get; }

    internal IO<DataConnection> Rows => IO.lift(() => new DataConnection(_rows));
}

internal sealed class ClickHouseBatch(DataConnection connection) {
    private readonly Atom<Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>> _pending =
        Atom(Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows) where TRow : class
        => _pending.SwapIO(held => held.Add((typeof(TRow), rows.AsEnumerable(), Copy<TRow>))).Map(_ => IO.pure((long)rows.Count));

    internal IO<Seq<long>> Flush()
        => toSeq(_pending.Value.GroupBy(static entry => entry.Row))
            .MapM(static entries => entries.First().Copy(entries.SelectMany(static entry => entry.Items)));

    private IO<long> Copy<TRow>(IEnumerable<object> items) where TRow : class
        => ClickHouseInterpreter.Copy(Rows, items.Cast<TRow>()).MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error));
}

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseDatabase database, Option<ClickHouseBatch> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Batch | StoreCapabilities.Rows | StoreCapabilities.MutateRows;

    public override async ValueTask DisposeAsync() {
        await batch.Match(Some: static _ => ValueTask.CompletedTask, None: database.Source.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    private IO<IO<TResult>> Run<TResult>(Type subject, Func<DataConnection, IO<TResult>> body)
        => batch.Match(
            Some: held => IO.pure(body(held.Rows).MapFail(error => Faulted(subject, error))),
            None: () => useAsync(database.Rows).Bind(body).Bracket().MapFail(error => Faulted(subject, error)).Map(static value => IO.pure(value)));

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => (from connection in useAsync(database.Rows)
                            let pending = new ClickHouseBatch(connection)
                            from read in IO.lift(() => plan(new ClickHouseInterpreter(Now, database, pending))).Flatten()
                            from copied in pending.Flush()
                            from value in read
                            select value)
                .Bracket()
                .MapFail(static error => Faulted(typeof(ClickHouseAddress), error)),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Scope: scope))),
        };

    private Fin<Unit> Unbatched<TRow>(object change, Option<Scope> scope)
        => Fault.Unless(batch.IsNone && scope.IsNone, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change, Scope: scope));

    // --- [TABLES]

    internal Fin<IO<IO<Unit>>> Optimize<T>(OptimizeMode mode, Option<Scope> scope) where T : class
        => Unbatched<T>(mode, scope).Map(_ => Run(typeof(T), rows => {
            string table = rows.GetTable<T>().GetTableName();
            string statement = mode switch {
                OptimizeMode.Merge => $"OPTIMIZE TABLE {table}",
                OptimizeMode.Final => $"OPTIMIZE TABLE {table} FINAL",
            };
            return IO.liftAsync(env => rows.ExecuteAsync(statement, env.Token)).Map(static _ => unit);
        }));

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => Unbatched<StoreSchema>(mode, None).Map(_ => (
                from client in use(IO.lift(() => new ClickHouseClient(
                    new ClickHouseClientSettings(database.Source.Settings) { UseSession = true, SessionId = Guid.NewGuid().ToString() })))
                from session in useAsync(IO.lift(() => new DataConnection(new DataOptions()
                    .UseMappingSchema(database.Mapping)
                    .UseConnection(ClickHouseTypes.Provider, new ClickHouseConnection(client), disposeConnection: true))))
                from steps in ClickHouseSchema.Reconcile(database, session, mode)
                select steps)
            .Bracket()
            .MapFail(static error => Faulted(typeof(StoreSchema), error))
            .Map(static steps => IO.pure(steps)));

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(database.Mapping, where, order, limit).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope)
        => Run(typeof(TResult), SqlTables.Query(build));

    // --- [WRITES]

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => Inserted(rows),
            WriteMode.Upsert or WriteMode.Merge => Keys<TRow>(mode).Map(_ => Inserted(rows)),
            WriteMode.Update or WriteMode.Delete => from allowed in Unbatched<TRow>(mode, scope)
                                                    from keys in Keys<TRow>(mode)
                                                    select rows.IsEmpty
                                                        ? IO.pure(IO.pure(0L))
                                                        : Run(typeof(TRow), db => Keyed(db, mode, keys, rows)),
        };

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
        => (Unbatched<TRow>(nameof(UpdateRows), scope), SqlTables.Update(database.Mapping, where, updates), where.Predicate(database.Mapping))
            .Apply((_, update, predicate) => updates.IsEmpty
                ? IO.pure(IO.pure(0L))
                : Run(typeof(TRow), db => Counted(db.GetTable<TRow>().Where(predicate), update(db).Map(static _ => unit))))
            .As();

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => (Unbatched<TRow>(nameof(DeleteRows), scope), where.Predicate(database.Mapping))
            .Apply((_, predicate) => Run(typeof(TRow), db => Deleted(db.GetTable<TRow>().Where(predicate))))
            .As();

    private static IO<long> Deleted<TRow>(IQueryable<TRow> held) where TRow : class => Counted(held, IO.liftAsync(env => held.DeleteAsync(env.Token)).Map(static _ => unit));

    private static IO<long> Counted<TRow>(IQueryable<TRow> held, IO<Unit> mutation) where TRow : class
        => from count in IO.liftAsync(env => held.LongCountAsync(env.Token))
           from applied in when(count > 0, mutation).As()
           select count;

    // --- [FAULTS]

    internal static Error Faulted(Type subject, Error error)
        => Error.Many(error.AsIterable().Map(leaf => leaf switch {
            Fault<DataReason> => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(DataReason.Unavailable, subject, inner: leaf),
            _ => leaf.Exception.Bind(Classified).Map<Error>(held => Fault.Of(held.Reason, subject, held.Row, leaf)).IfNone(leaf),
        }).ToSeq());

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
