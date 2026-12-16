using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.Copy;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Interceptors;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ClickHouseDatabase(ClickHouseDataSource Source, MappingSchema Mapping, Option<StoreSchema> Schema, HashMap<Type, TableLayout> Layouts) {
    private readonly DataOptions _rows = new DataOptions()
        .UseMappingSchema(Mapping)
        .UseInterceptor(new ServerFaults())
        .UseConnectionFactory(ClickHouseTypes.Provider, _ => Source.CreateConnection());

    internal IO<DataConnection> Rows => IO.lift(() => new DataConnection(_rows));

    internal IO<DataConnection> Session
        => IO.lift(() => new DataConnection(new DataOptions()
            .UseMappingSchema(Mapping)
            .UseInterceptor(new ServerFaults())
            .UseConnection(ClickHouseTypes.Provider, new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true }), disposeConnection: true)));
}

internal abstract record PendingRows {
    internal abstract IO<long> Copied(DataConnection connection);
}

internal sealed record PendingRows<T>(Seq<T> Rows) : PendingRows where T : class {
    internal override IO<long> Copied(DataConnection connection)
        => IO.liftAsync(env => connection.BulkCopyAsync(Rows, env.Token)).MapFail(static error => ClickHouseInterpreter.Faulted(typeof(T), error)).Map(static copied => copied.RowsCopied);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ServerFaults : ExceptionInterceptor {
    public override void ProcessException(ExceptionEventData eventData, Exception exception)
        => ClickHouseInterpreter.Faulted(typeof(ClickHouseAddress), Error.New(exception)).Throw();
}

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseDatabase database, Option<(DataConnection Rows, Atom<HashMap<Type, PendingRows>> Pending)> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    internal ClickHouseDatabase Database => database;

    protected override MappingSchema Mapping => database.Mapping;

    public override async ValueTask DisposeAsync() {
        await batch.Match(Some: static _ => ValueTask.CompletedTask, None: database.Source.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    internal static IO<IO<TResult>> Ran<TResult>(IO<DataConnection> open, Func<DataConnection, IO<TResult>> run)
        => useAsync(open).Bind(run).Bracket().Map(static value => IO.pure(value));

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.Batch => unit,
            Scope.ReadTransaction or Scope.WriteTransaction => base.Accepts(scope),
        };

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => (from rows in useAsync(database.Rows)
                            from pending in IO.lift(static () => Atom(HashMap<Type, PendingRows>()))
                            from read in IO.lift(() => plan(new ClickHouseInterpreter(Now, database, (rows, pending)))).Flatten()
                            from copied in toSeq(pending.Value.Values).MapM(held => held.Copied(rows))
                            from value in read
                            select value).Bracket(),
            Scope.ReadTransaction or Scope.WriteTransaction => base.RunScope(scope, plan),
        };

    // --- [ROWS]

    protected override Fin<IO<DataConnection>> Connection(Option<Scope> scope) => batch.Match(Some: static held => IO.pure(held.Rows), None: () => database.Rows);

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => batch.Match(
                Some: held => held.Pending
                    .SwapIO(pending => pending.AddOrUpdate(
                        typeof(TRow),
                        waiting => new PendingRows<TRow>(((PendingRows<TRow>)waiting).Rows + rows),
                        new PendingRows<TRow>(rows)))
                    .Map(_ => IO.pure((long)rows.Count)),
                None: () => Ran(database.Rows, new PendingRows<TRow>(rows).Copied)),
            WriteMode.Update or WriteMode.Upsert or WriteMode.Delete or WriteMode.Merge => Unbatched<TRow>(mode).Bind(_ => base.WriteRows(mode, rows, scope)),
        };

    protected override IO<long> Written<TRow>(DataConnection db, WriteMode mode, Seq<TRow> rows) {
        const int Matched = 1_000;
        Seq<ColumnDescriptor> keys = Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
        Func<TRow, Seq<object?>> key = row => keys.Map(column => column.GetProviderValue(row)).Strict();
        return toSeq(rows.Rev().DistinctBy(key).Reverse().Chunk(Matched))
            .MapM(chunk =>
                from stored in IO.pure(chunk.AsEnumerable()).Map(keyed => db.GetTable<TRow>().Where(row => keyed.Contains(row)))
                from found in IO.liftAsync(env => stored.ToArrayAsync(env.Token))
                from removed in when(found is not [], IO.liftAsync(env => stored.DeleteAsync(env.Token)).Map(static _ => unit)).As()
                let held = toHashSet(toSeq(found).Map(key))
                let kept = toSeq(chunk).Filter(row => mode switch {
                    WriteMode.Delete => false,
                    WriteMode.Update => held.Contains(key(row)),
                    WriteMode.Insert or WriteMode.BulkCopy or WriteMode.Upsert or WriteMode.Merge => true,
                }).Strict()
                from copied in unless(kept.IsEmpty, new PendingRows<TRow>(kept).Copied(db).Map(static _ => unit)).As()
                select mode is WriteMode.Delete ? found.LongLength : kept.Count)
            .MapFail(static error => Faulted(typeof(TRow), error))
            .Map(static counts => counts.Sum(static count => count));
    }

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Mutated(where, nameof(UpdateRows), () => base.UpdateRows(where, updates, scope));

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) => Mutated(where, nameof(DeleteRows), () => base.DeleteRows(where, scope));

    private Fin<IO<IO<long>>> Mutated<TRow>(Filter<TRow> where, string hook, Func<Fin<IO<IO<long>>>> mutation) where TRow : class
        => Unbatched<TRow>(hook).Bind(_ => (where.Predicate(Mapping), mutation())
            .Apply((predicate, mutating) =>
                from matched in Ran(database.Rows, rows => IO.liftAsync(env => rows.GetTable<TRow>().LongCountAsync(predicate, env.Token)))
                from mutated in mutating
                select matched)
            .As());

    private Fin<Unit> Unbatched<TRow>(object change)
        => Fault.Unless(batch.IsNone, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change));

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => Ran(database.Session, session =>
            from steps in ClickHouseSchema.Planned(database, session)
            from allowed in guard<Error>(
                mode is SchemaMode.PlanOnly || !steps.Exists(step => step is SchemaStep.Hazard || (step is SchemaStep.Rebuild && mode is SchemaMode.ApplySafe)),
                () => Fault.Of(DataReason.SchemaBlocked, steps))
            let statements = steps.Filter(_ => mode is not SchemaMode.PlanOnly).Bind(static step => step switch {
                SchemaStep.Create { Sql: var statement } => Seq(statement),
                SchemaStep.Alter { Sql: var statement } => Seq(statement),
                SchemaStep.Rebuild { Sql: var rebuilt } => rebuilt,
                SchemaStep.Hazard => [],
            })
            from ran in statements.MapM(statement => IO.liftAsync(env => session.ExecuteAsync(statement, env.Token)))
            select steps);

    // --- [FAULTS]

    internal static Error Faulted(object subject, Error error)
        => (error.Is(Errors.TimedOut) ? Some<Exception>(new TimeoutException()) : error.Exception)
            .Bind(static Option<(DataReason Reason, Option<int> Row)> (thrown) => thrown switch {
                ClickHouseServerException { ErrorCode: var code } => ((ClickHouseErrorCode)code switch {
                    ClickHouseErrorCode.UnknownTable or ClickHouseErrorCode.TableIsDropped or ClickHouseErrorCode.UnknownDatabase or ClickHouseErrorCode.NoSuchColumnInTable
                        or ClickHouseErrorCode.UnknownIdentifier => DataReason.SchemaBlocked,
                    ClickHouseErrorCode.AccessDenied or ClickHouseErrorCode.AuthenticationFailed or ClickHouseErrorCode.UnknownUser or ClickHouseErrorCode.WrongPassword
                        or ClickHouseErrorCode.RequiredPassword or ClickHouseErrorCode.IpAddressNotAllowed or ClickHouseErrorCode.ReadOnly => DataReason.AccessDenied,
                    ClickHouseErrorCode.TooManySimultaneousQueries or ClickHouseErrorCode.TooManyParts or ClickHouseErrorCode.ServerOverloaded => DataReason.Throttled,
                    ClickHouseErrorCode.MemoryLimitExceeded or ClickHouseErrorCode.TimeoutExceeded or ClickHouseErrorCode.TooSlow or ClickHouseErrorCode.SocketTimeout
                        or ClickHouseErrorCode.NetworkError or ClickHouseErrorCode.NoFreeConnection or ClickHouseErrorCode.AllConnectionTriesFailed or ClickHouseErrorCode.Aborted
                        or ClickHouseErrorCode.TableIsReadOnly or ClickHouseErrorCode.SessionIsLocked or ClickHouseErrorCode.QueryWasCancelled or ClickHouseErrorCode.KeeperException
                        => DataReason.Unavailable,
                    ClickHouseErrorCode.TableAlreadyExists or ClickHouseErrorCode.DatabaseAlreadyExists => DataReason.Taken,
                    ClickHouseErrorCode.NotImplemented => DataReason.Unsupported,
                    _ => DataReason.Invalid,
                }, Option<int>.None),
                ClickHouseBulkCopySerializationException { RowIndex: var row } => (DataReason.Invalid, Some(row)),
                HttpRequestException or TimeoutException => (DataReason.Unavailable, Option<int>.None),
                LinqToDBException => (DataReason.Invalid, Option<int>.None),
                _ => None,
            })
            .Map<Error>(held => Fault.Of(held.Reason, subject, held.Row, error))
            .IfNone(error);
}
