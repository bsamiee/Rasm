using System.Collections.Generic;
using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Linq.Expressions;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Projections;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using Marten;
using Marten.Events;
using Marten.Exceptions;
using Marten.Services;
using NodaTime;
using Npgsql;
using Npgsql.Replication;
using NpgsqlTypes;
using Pgvector;
using Rasm.Storage.Digests;
using Rasm.Storage.Records;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Databases.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TextTag(string Value) {
    internal const string Suffix = "text_tag";
    private const char Separator = '\u001F';

    internal Option<(string Kind, string Value)> Pair => Value.Split(Separator, 2) is [var kind, var value] ? Some((kind, value)) : None;

    internal static Fin<Seq<TextTag>> From(Seq<(string Kind, string Value)> tags)
        => Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains(Separator, StringComparison.Ordinal)), StorageReason.Invalid, tags)
            .Map(_ => tags.Distinct().Map(static tag => new TextTag($"{tag.Kind}{Separator}{tag.Value}")).Strict());
}

internal sealed class PostgresInterpreter(IO<Instant> now, PostgresSources sources, Option<(DataConnection Db, Scope Scope)> ambient)
    : SqlInterpreter(now, sources.Dialect, sources, ambient) {
    private static readonly IComparer<NpgsqlTid> s_tidOrder = Comparer<NpgsqlTid>.Create(static (left, right)
        => left.BlockNumber != right.BlockNumber
            ? left.BlockNumber.CompareTo(right.BlockNumber)
            : left.OffsetNumber.CompareTo(right.OffsetNumber));

    internal PostgresSources Sources { get; } = sources;

    protected override StoreCapabilities Capabilities
        => base.Capabilities | StoreCapabilities.Maintain | StoreCapabilities.Events | StoreCapabilities.Search
            | StoreCapabilities.Watch | StoreCapabilities.ReadyWatch | StoreCapabilities.Follow | StoreCapabilities.Publish;

    protected override MappingSchema Mapping => Sources.Mapping;

    // --- [SESSIONS]

    protected override IO<Instant> At(DataConnection db)
        => Sources.Address.ServerClock && AmbientScope.IsNone ? Scalar<Instant>(db, "SELECT clock_timestamp()") : Now;

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new PostgresInterpreter(now, Sources, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body) {
        return Sources.RequiredFence.ValueIO.Bind(required => Sources.Written.ValueIO.Bind(held => Open(required, held)));

        IO<T> Open(long required, (Option<WalFence> Fence, long Observed, bool UnknownCommit) held) {
            (SqlAccess route, NpgsqlTransactionOptions options) = (access, isolation.Exists(static level => level is IsolationLevel.Serializable)) switch {
                (SqlAccess.Read, true) => (SqlAccess.Write, NpgsqlTransactionOptions.ReadOnly | NpgsqlTransactionOptions.Deferrable),
                (SqlAccess.Read, false) => (held.UnknownCommit || held.Observed < required ? SqlAccess.Write : SqlAccess.Read, NpgsqlTransactionOptions.ReadOnly),
                (SqlAccess.Write or SqlAccess.Direct, _) => (access, NpgsqlTransactionOptions.None),
            };
            return PostgresSources.Opened(Sources[route]).Using(Use, (connection, outcome) => Released(connection.DisposeAsync, outcome));

            IO<T> Use(NpgsqlConnection connection) {
                IO<T> work = isolation.Match(
                    Some: level => InTransaction(connection, level, options),
                    None: () => Connected(connection).Using(body).Bind(value => RecordFence(connection, value).Uninterrupted));
                return when(route is SqlAccess.Read && Sources.Replicated,
                    held.Fence.Filter(static fence => fence.Lsn > default(NpgsqlLogSequenceNumber))
                        .Fold(unitIO, (_, fence) => ReachedFence(connection, fence, Sources.Address.Limits.Statement)))
                    .Bind(_ => work).As();
            }
        }

        IO<T> InTransaction(NpgsqlConnection connection, IsolationLevel level, NpgsqlTransactionOptions options)
            => IO.liftVAsync(env => connection.BeginTransactionAsync(level, options, env.Token)).Using(
                transaction => IO.liftVAsync(env => Transact(transaction, connection, env).Uninterrupted.RunAsync(env)),
                (transaction, outcome) => Released(transaction.DisposeAsync, outcome));

        IO<T> Transact(NpgsqlTransaction transaction, NpgsqlConnection connection, EnvIO caller)
            => IO.liftVAsync(() => IO.lift(() => new DataConnection(Sources.Options.UseTransaction(PostgresSources.Provider, transaction)))
                    .Using(body).RunAsync(caller))
                .Try().runFin.As().Bind(held => held.Match(
                    Succ: value => caller.Token.IsCancellationRequested
                        ? Rollback(transaction, Errors.Cancelled)
                        : IO.liftAsync(() => transaction.CommitAsync(CancellationToken.None).ToUnit()).Try().runFin.As()
                            .Bind(committed => committed.Match(
                                Succ: _ => RecordFence(connection, value),
                                Fail: error => CommitFailed(error))),
                    Fail: cause => Rollback(transaction, cause)));

        IO<T> Rollback(NpgsqlTransaction transaction, Error cause)
            => IO.liftAsync(() => transaction.RollbackAsync(CancellationToken.None).ToUnit()).Try().runFin.As()
                .Bind(rolled => IO.fail<T>(rolled.Match(
                    Succ: _ => new StorageFailure(WriteDisposition.RolledBack, nameof(DbTransaction.Rollback), Faulted(cause)),
                    Fail: error => new StorageFailure(WriteDisposition.Unknown, nameof(DbTransaction.Rollback), Faulted(cause + error)))));

        IO<T> CommitFailed(Error cause)
            => cause.Exception.Exists(static error => error is PostgresException {
                SqlState: PostgresErrorCodes.SerializationFailure or PostgresErrorCodes.DeadlockDetected or PostgresErrorCodes.LockNotAvailable
                    or PostgresErrorCodes.ForeignKeyViolation or PostgresErrorCodes.UniqueViolation or PostgresErrorCodes.CheckViolation
                    or PostgresErrorCodes.NotNullViolation or PostgresErrorCodes.ExclusionViolation,
            })
                ? IO.fail<T>(new StorageFailure(WriteDisposition.RolledBack, nameof(DbTransaction.Commit), Faulted(cause)))
                : Sources.Written.SwapIO(state => state with { UnknownCommit = true })
                    .Bind(_ => IO.fail<T>(new StorageFailure(WriteDisposition.Unknown, nameof(DbTransaction.Commit), Faulted(cause))));

        IO<T> RecordFence(NpgsqlConnection connection, T result)
            => access is SqlAccess.Write && Sources.Replicated ? Fenced(result, Connected(connection).Using(Noted)) : IO.pure(result);

        IO<Unit> Released(Func<ValueTask> dispose, Fin<T> outcome)
            => IO.liftVAsync(() => dispose().ToUnit()).MapFail(error => outcome.Match(
                Succ: value => access is SqlAccess.Write ? new StorageFailure(WriteDisposition.Committed, value, Faulted(error)) : Faulted(error),
                Fail: _ => Faulted(error)));
    }

    private IO<DataConnection> Connected(NpgsqlConnection connection)
        => IO.lift(() => new DataConnection(Sources.Options.UseConnection(PostgresSources.Provider, connection, disposeConnection: false)));

    internal Fin<Execution<T>> Evented<T>(SqlAccess access, Func<DataConnection, IDocumentSession, Instant, IO<T>> run, Option<StreamKey> stream, Option<Scope> scope = default)
        => stream.Traverse(Sources.Address.Identified).As().Bind(_ => Session(
            access,
            (db, at) => Sources.Clock.Run(at,
                IO.lift(Optional(db.Transaction as NpgsqlTransaction).ToFin(Fault.Of(StorageReason.Unsupported, (Engine: typeof(IDocumentStore), Access: access))))
                    .Map(transaction => Sources.Events.LightweightSession(SessionOptions.ForTransaction(transaction)))
                    .Using(session => run(db, session, at))),
            Some(IsolationLevel.ReadCommitted),
            scope));

    internal Fin<Execution<T>> Locked<T>(Func<DataConnection, Instant, IO<T>> run, Option<Scope> scope = default)
        => Session(SqlAccess.Direct, (db, at) => IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token))
            .Bind(open => Lock((NpgsqlConnection)open, db, held => run(held, at))), scope: scope);

    private IO<T> Lock<T>(NpgsqlConnection connection, DataConnection db, Func<DataConnection, IO<T>> body)
        => from direct in PostgresSources.VerifyDirect(connection)
           let key = unchecked((int)ContentKeys.Of("schema", hash => hash.Text(Sources.Address.DatabaseSchema)))
           let limits = Seq(
               (Name: "lock_timeout", Value: Milliseconds(Sources.Address.Limits.Lock)),
               (Name: "statement_timeout", Value: "0"), (Name: "transaction_timeout", Value: "0"))
           from prior in Settings(db, limits)
           from locked in IO.liftAsync(env => connection.GetGlobalLock(key, env.Token).ToUnit()).Using(
                   _ => body(db).Bind(result => Fenced(result, Noted(db)).Uninterrupted),
                   _ => IO.liftAsync(() => connection.ReleaseGlobalLock(key, CancellationToken.None).ToUnit()))
               .Ensuring(Settings(db, toSeq(prior)))
           select locked;

    private static IO<(string Name, string Value)[]> Settings(DataConnection db, Seq<(string Name, string Value)> changes)
        => IO.liftAsync(env => db.QueryToArrayAsync(
            static row => (Name: row.GetString(0), Value: row.GetString(1)),
            """
            WITH previous AS MATERIALIZED (
                SELECT name, current_setting(name) AS value, requested
                FROM unnest(@names, @values) AS changes(name, requested)
            )
            SELECT name, value, set_config(name, requested, false) FROM previous
            """,
            env.Token,
            new DataParameter("names", changes.Map(static change => change.Name).ToArray()),
            new DataParameter("values", changes.Map(static change => change.Value).ToArray())));

    internal static IO<int> Run(DataConnection db, string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token));

    internal static IO<T> Scalar<T>(DataConnection db, string sql) => IO.liftAsync(env => db.ExecuteAsync<T>(sql, env.Token));

    internal static IO<Seq<TRow>> QueryUnion<TRow>(DataConnection db, Seq<string> queries) {
        string columns = PostgresSources.Listed(toSeq(db.MappingSchema.GetEntityDescriptor(typeof(TRow)).Columns));
        return queries switch {
            { IsEmpty: true } => IO.pure(Seq<TRow>()),
            _ => IO.liftAsync(env => db.QueryToArrayAsync<TRow>(
                    $"SELECT {columns} FROM ({string.Join("\nUNION ALL\n", queries.Map((query, index) => string.Create(
                        CultureInfo.InvariantCulture, $"SELECT {index} AS _ord, _q.* FROM ({query}) AS _q({columns})")))}) AS _u ORDER BY _ord",
                    env.Token))
                .Map(static rows => toSeq(rows)),
        };
    }

    // --- [POSITIONS]

    internal static IO<NpgsqlLogSequenceNumber> Position(DataConnection db) => Scalar<NpgsqlLogSequenceNumber>(db, "SELECT pg_current_wal_insert_lsn()");

    private IO<T> Fenced<T>(T committed, IO<Unit> note)
        => note.Map(_ => committed).IfFail(error => Sources.RequiredFence.SwapIO(static previous => previous + 1)
            .Bind(_ => IO.fail<T>(new StorageFailure(WriteDisposition.Committed, committed, Faulted(error)))));

    internal IO<Unit> Noted(DataConnection db)
        => when(Sources.Replicated,
            from required in Sources.RequiredFence.ValueIO
            from rows in IO.liftAsync(env => db.QueryToArrayAsync(
                static row => new WalFence(row.GetInt64(0), row.GetInt32(1), row.GetFieldValue<NpgsqlLogSequenceNumber>(2)),
                "SELECT (SELECT system_identifier FROM pg_control_system()), (SELECT timeline_id FROM pg_control_checkpoint()), pg_current_wal_insert_lsn()",
                env.Token))
            from advanced in Sources.Written.SwapIO(held => held with {
                Fence = Some(held.Fence.Match(
                    Some: prior => (prior.SystemId == rows[0].SystemId, rows[0].TimelineId.CompareTo(prior.TimelineId)) switch {
                        (true, < 0) => prior,
                        (true, 0) => prior with { Lsn = NpgsqlLogSequenceNumber.Larger(prior.Lsn, rows[0].Lsn) },
                        _ => rows[0],
                    },
                    None: () => rows[0])),
                Observed = Math.Max(held.Observed, required),
            })
            select unit).As();

    internal Fin<Execution<Unit>> WaitForPosition(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position, Option<Scope> scope)
        => Fault.Unless(scope.IsNone && AmbientScope.IsNone, StorageReason.Unsupported, (Scope: scope, Operation: nameof(PostgresAddress.WaitForLsn)))
            .Bind(_ => (position is WalPosition.PrimaryFlush ? Some(Sources.Direct) : Sources.Standby)
                .ToFin(Fault.Of(StorageReason.Unsupported, (Operation: nameof(PostgresAddress.WaitForLsn), Position: position))))
            .Map(source => Execution.Direct(PostgresSources.Opened(source).Using(connection => Reached(connection, lsn, timeout, position))
                .MapFail(Faulted)));

    private static IO<Unit> ReachedFence(NpgsqlConnection connection, WalFence fence, NodaTime.Duration timeout) {
        const string LineageQuery =
            "SELECT pg_is_in_recovery(), (SELECT system_identifier FROM pg_control_system()), (SELECT timeline_id FROM pg_control_checkpoint())";
        return IO.lift(() => new NpgsqlCommand(LineageQuery, connection)).Using(command =>
                IO.liftAsync(env => command.ExecuteReaderAsync(env.Token)).Using(reader =>
                    from hasRow in IO.liftAsync(env => reader.ReadAsync(env.Token))
                    from present in guard<Error>(hasRow, () => Fault.Of(StorageReason.Unavailable, (fence.Lsn, Status: (object?)"lineage unavailable")))
                    select (InRecovery: reader.GetBoolean(0), SystemId: reader.GetInt64(1), TimelineId: reader.GetInt32(2))))
            .Bind(state => state.InRecovery
                ? state.SystemId == fence.SystemId && state.TimelineId <= fence.TimelineId
                    ? Reached(connection, fence.Lsn, timeout, WalPosition.StandbyReplay)
                    : IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (fence.Lsn, Status: (object?)"lineage mismatch")))
                : state.SystemId == fence.SystemId && state.TimelineId == fence.TimelineId
                    ? unitIO
                    : IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (fence.Lsn, Status: (object?)"not in recovery"))));
    }

    private static IO<Unit> Reached(NpgsqlConnection connection, NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position)
        => IO.lift(() => new NpgsqlCommand(
                $"WAIT FOR LSN '{lsn}' WITH (MODE '{position switch {
                    WalPosition.StandbyReplay => "standby_replay",
                    WalPosition.StandbyWrite => "standby_write",
                    WalPosition.StandbyFlush => "standby_flush",
                    WalPosition.PrimaryFlush => "primary_flush",
                }}', TIMEOUT '{Milliseconds(timeout)}', NO_THROW)",
                connection) { CommandTimeout = 0 })
            .Using(static wait => IO.liftAsync(env => wait.ExecuteScalarAsync(env.Token)))
            .Bind(status => status switch {
                "success" => unitIO,
                _ => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (Lsn: lsn, Status: status))),
            });

    internal static string Milliseconds(NodaTime.Duration span) => string.Create(CultureInfo.InvariantCulture, $"{(long)span.TotalMilliseconds}ms");

    // --- [MAINTENANCE]

    protected override Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode)
        => PostgresSchema.Read(Sources).Bind(schema => mode is SchemaMode.PlanOnly
            ? Session(SqlAccess.Direct, (db, at) => schema.Reconcile(Sources, db, at, mode))
            : Locked((db, at) => schema.Reconcile(Sources, db, at, mode)));

    protected override Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention)
        => from upkeep in PostgresMaintenance.Run(Sources, mode, retention, (access, read) => Opened(access, None, read))
           from plan in Locked((db, at) =>
               from cleared in Cleared<NpgsqlTid>(db, at, mode, retention)
               from changes in upkeep(db, at)
               select cleared + changes)
           select Execution.Direct(plan.Run() | @catch(
               StorageReason.Unsupported.IsCauseOf,
               static error => IO.pure(Seq<MaintenanceStep>(new MaintenanceStep.Finding(nameof(PostgresConnections.Direct), error.Message)))));

    // --- [EVENTS]

    protected override Fin<Execution<StreamReceipt>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags) {
        Fin<Execution<StreamReceipt>> Save(Func<IDocumentSession, IEvent[], IO<Unit>> append)
            => TextTag.From(tags).Bind(marked => Evented(SqlAccess.Write, (_, session, at) =>
                from built in IO.lift(() => Built(session, events, marked, at))
                from appended in append(session, built)
                from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
                select Receipt(built[^1]), stream));

        IO<Unit> Append(IDocumentSession session, IEvent[] built) => IO.lift(() => ignore(stream.Switch(state: (session.Events, Built: built),
            guid: static (state, id) => state.Events.Append(id, state.Built),
            @string: static (state, key) => state.Events.Append(key, state.Built))));

        return when.Match(
            Some: stated => stated switch {
                Precondition.Absent => Save((session, built) => IO.lift(() =>
                    ignore(stream.Switch(state: (session.Events, Built: built),
                        guid: static (state, id) => state.Events.StartStream(id, state.Built),
                        @string: static (state, key) => state.Events.StartStream(key, state.Built))))),
                Precondition.Exists => Save((session, built) => IO.liftAsync(env => stream.Switch(state: (session.Events, env.Token, Built: built),
                    guid: static (state, id) => state.Events.AppendExclusive(id, state.Token, [.. state.Built]).ToUnit(),
                    @string: static (state, key) => state.Events.AppendExclusive(key, state.Token, [.. state.Built]).ToUnit()))),
                Precondition.AtVersion { Version: var version } =>
                    from valid in Fault.Unless(version >= 0 && version <= long.MaxValue - events.Count, StorageReason.Invalid, (Stream: stream, When: stated))
                    let expected = version + events.Count
                    from plan in Save((session, built) => IO.lift(() =>
                        ignore(stream.Switch(state: (session.Events, Expected: expected, Built: built),
                            guid: static (state, id) => state.Events.Append(id, state.Expected, state.Built),
                            @string: static (state, key) => state.Events.Append(key, state.Expected, state.Built)))))
                    select Execution.Direct(plan.Run() | @catch(StorageReason.Taken.IsCauseOf, error =>
                        IO.fail<StreamReceipt>(Fault.Of(StorageReason.Conflict, (Stream: stream, When: stated), inner: error)))),
                Precondition.Matching => Fault.Of(StorageReason.Unsupported, (Stream: stream, When: stated)),
            },
            None: () => Save(Append));
    }

    protected override Fin<Execution<Seq<RecordedEvent<TEvent>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => from marked in TextTag.From(tags)
           from bounded in Fault.Unless(
               stream.IsSome || (Sources.Address.Coordinator.IsSome && !Sources.Address.AsyncProjections.IsEmpty),
               StorageReason.Unsupported,
               (Log: typeof(TEvent), Sources.Address.Daemon))
           from plan in Evented(SqlAccess.Read, (db, session, _) => Recorded<TEvent>(db, session, stream, marked, fromSequence, limit), stream)
           select plan;

    private IO<Seq<RecordedEvent<TEvent>>> Recorded<TEvent>(DataConnection db, IDocumentSession session, Option<StreamKey> stream, Seq<TextTag> tags, long fromSequence,
        Option<int> limit) where TEvent : class {
        Option<Type[]> knownTypes = typeof(TEvent) == typeof(object)
            ? Option<Type[]>.None
            : Some<Type[]>([
                .. Sources.Events.Options.Events.AllKnownEventTypes().Select(static known => known.EventType)
                    .Append(typeof(TEvent))
                    .Where(static type => type is { IsAbstract: false, IsInterface: false } && type.IsAssignableTo(typeof(TEvent)))
                    .Distinct(),
            ]);
        IQueryable<IEvent> selected = knownTypes.Fold(
            stream.Fold(
                session.Events.QueryAllRawEvents(),
                static (IQueryable<IEvent> rows, StreamKey key) => key.Switch(state: rows,
                    guid: static (query, id) => query.Where(recorded => recorded.StreamId == id),
                    @string: static (query, text) => query.Where(recorded => recorded.StreamKey == text))),
            static (rows, types) => rows.Where(recorded => recorded.EventTypesAre(types)));
        return from mark in stream.IsSome
                   ? IO.pure(long.MaxValue)
                   : Scalar<long>(db, $"SELECT COALESCE(max(last_seq_id), 0) FROM {Logged("mt_event_progression")} WHERE name = '{ShardState.HighWaterMark}'")
               let ordered = tags
                   .Fold(selected, static (rows, tag) => rows.Where(recorded => recorded.HasTag(tag)))
                   .Where(recorded => recorded.Sequence > fromSequence && recorded.Sequence <= mark)
                   .OrderBy(static recorded => recorded.Sequence)
               from found in IO.liftAsync(env => QueryableExtensions.ToListAsync(
                   limit.Fold(ordered.AsQueryable(), static (rows, count) => rows.Take(count)), env.Token))
               from marked in found.Count is 0
                   ? IO.pure<(long Sequence, TextTag Tag)[]>([])
                   : IO.liftAsync(env => db.QueryToArrayAsync(
                       static row => (Sequence: row.GetInt64(0), Tag: new TextTag(row.GetString(1))),
                       $"SELECT seq_id, value FROM {Logged($"mt_event_tag_{TextTag.Suffix}")} WHERE seq_id = ANY(@sequences)",
                       env.Token,
                       new DataParameter("sequences", found.Select(static recorded => recorded.Sequence).ToArray())))
               let tagged = marked.ToLookup(static row => row.Sequence, static row => row.Tag.Pair)
               select toSeq(found).Choose(recorded => recorded.Data is TEvent data
                   ? Some(new RecordedEvent<TEvent>(Streamed(recorded), recorded.Version, recorded.Sequence, Instant.FromDateTimeOffset(recorded.Timestamp), data,
                       toSeq(tagged[recorded.Sequence]).Somes()))
                   : None);
    }

    internal static IEvent[] Built<TEvent>(IDocumentSession session, Seq<TEvent> stated, Seq<TextTag> tags, Instant at) where TEvent : class {
        DateTimeOffset stamped = at.ToDateTimeOffset();
        return [
            .. stated.Map(data => {
                IEvent built = session.Events.BuildEvent(data);
                built.Timestamp = stamped;
                _ = tags.Iter(tag => built.AddTag(tag));
                return built;
            }),
        ];
    }

    internal static StreamReceipt Receipt(IEvent last) => new(Streamed(last), last.Version, last.Sequence);

    private static StreamKey Streamed(IEvent recorded) => recorded.StreamKey is { } text ? new StreamKey(text) : new StreamKey(recorded.StreamId);

    private string Logged(string table) => $"{PostgresSources.Quote(Sources.Address.DatabaseSchema)}.{table}";

    // --- [SEARCH]

    protected override Fin<Execution<Seq<Hit<TRow>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => (Indexed<TRow>(), filter.Traverse(held => held.Predicate(Mapping)).As())
            .Apply(static (indexed, predicate) => (indexed.Entity, indexed.Lexical, indexed.Vectors, Predicate: predicate))
            .As()
            .Bind(search => {
                Option<VectorMetric> vectorMetric = mode.Nearest.Bind(embedding => search.Vectors
                    .Filter(static spec => spec.Quantization is not VectorQuantization.Int8)
                    .Find(candidate => candidate.Dimensions == embedding.Length)
                    .Map(static spec => spec.Metric));
                return Searched(
                    mode,
                    limit,
                    Dialect.RowIdColumn,
                    search.Lexical.Map(static side => side.Column),
                    search.Predicate,
                    (rowId, lexemes, depth) => Worded(search.Lexical, rowId, lexemes, search.Predicate, depth),
                    (rowId, embedding, depth) => Nearest(search.Entity, search.Vectors, rowId, embedding, search.Predicate, mode.VectorSearch, depth),
                    vectorMetric,
                    s_tidOrder);
            });

    protected override Fin<Execution<Unit>> RebuildIndex<TRow>()
        => from indexed in Indexed<TRow>()
           from supported in indexed.Vectors.Traverse(static spec => PostgresSchema.VectorMethod(spec.Kind)).As()
           let table = PostgresSources.Named(indexed.Entity).ToString()
           let indexes = indexed.Lexical.Map(static side => (Name: side.Index, Train: false))
               + indexed.Vectors.Map(spec => (Name: PostgresSources.Qualified(indexed.Entity, spec.Name), Train: spec.Kind is VectorIndexKind.IvfFlat))
           from stated in Fault.Unless(!indexes.IsEmpty, StorageReason.Unsupported, (Row: typeof(TRow), Operation: nameof(RebuildIndex)))
           from plan in Locked((db, _) =>
               from lists in indexes.Exists(static index => index.Train)
                   ? (from analyzed in Run(db, $"ANALYZE {table}")
                      from count in Scalar<long>(db, $"SELECT {PostgresSchema.Lists(SqlCheck.Regclass(table))}")
                      select Some(count))
                   : IO.pure(Option<long>.None)
               from rebuilt in indexes.MapM(index => Reindexed(db, index.Name, index.Train ? lists : None))
               select unit)
           select plan;

    private static IO<int> Reindexed(DataConnection db, string index, Option<long> lists)
        => lists.Traverse(count => Run(db, string.Create(CultureInfo.InvariantCulture, $"ALTER INDEX {index} SET (lists = {count})"))).As()
            .Bind(_ => Run(db, $"REINDEX INDEX CONCURRENTLY {index}"));

    private Fin<(EntityDescriptor Entity, Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> Lexical, Seq<SchemaSpec<TRow>.Vector> Vectors)> Indexed<TRow>()
        where TRow : class
        => from specs in Sources.Schema.Specs<TRow>().ToFin(Fault.Of(StorageReason.Unsupported, typeof(TRow)))
           let entity = Mapping.GetEntityDescriptor(typeof(TRow))
           let fields = specs.AsEnumerable().OfType<SchemaSpec<TRow>.Bm25>()
               .SelectMany(spec => spec.Columns.AsEnumerable(), static (spec, side) => (spec.Name, spec.Config, side.Column.MemberName, side.Weight))
           from lexical in toSeq(fields)
               .Traverse(side => entity.Described(side.MemberName)
                   .Map(column => (Column: column, side.Weight, Index: PostgresSources.Qualified(entity, PostgresSchema.IndexName(side.Name, column)), side.Config)))
               .As()
           select (Entity: entity, Lexical: lexical, Vectors: toSeq(specs.AsEnumerable().OfType<SchemaSpec<TRow>.Vector>()).Strict());

    private static Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Worded<TRow>(Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> sides,
        Expression<Func<TRow, NpgsqlTid>> rowId, Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes, Option<Expression<Func<TRow, bool>>> predicate, int depth)
        where TRow : class
        => Fault.Unless(!sides.IsEmpty, StorageReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))
            .Map(_ => string.Join(' ', lexemes.Filter(static lexeme => !lexeme.IsExcluded).Map(static lexeme => lexeme.Text)))
            .Map(Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>> (text) => db =>
                from tuned in Tuned(db, ("default_text_search_config", SqlCheck.Literal(sides[0].Config)))
                let eligible = lexemes.Filter(static term => term.IsExcluded)
                    .Fold(Kept(db, predicate), (rows, term) => sides.Fold(rows, (clean, other) =>
                        clean.Where(row => !SearchSql.Holds(Sql.Property<string>(row, other.Column.MemberName), other.Config, term.Text))))
                let phrases = lexemes.Filter(static term => term is { IsPhrase: true, IsExcluded: false }).Strict()
                let ranked = sides
                    .Map(side => phrases
                        .Fold(eligible, (rows, phrase) => rows.Where(row => SearchSql.Holds(Sql.Property<string>(row, side.Column.MemberName), side.Config, phrase.Text)))
                        .OrderBy(row => SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index))
                        .Take(depth)
                        .Select(StoreMapping.Project(rowId, (row, id) => new {
                            Row = id,
                            Score = -side.Weight * SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index),
                        })))
                    .Aggregate(static (left, right) => left.Concat(right))
                    .GroupBy(static hit => hit.Row, static hit => hit.Score)
                    .Select(static scores => new { Row = scores.Key, Score = scores.Sum() })
                    .OrderByDescending(static hit => hit.Score)
                from found in IO.liftAsync(env => ranked.ToArrayAsync(env.Token))
                select toSeq(found).Map(static hit => (hit.Row, hit.Score)));

    private Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Nearest<TRow>(EntityDescriptor entity, Seq<SchemaSpec<TRow>.Vector> specs,
        Expression<Func<TRow, NpgsqlTid>> rowId, ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, VectorSearchMode searchMode, int depth)
        where TRow : class {
        Seq<SchemaSpec<TRow>.Vector> available = specs.Filter(static spec => spec.Quantization is not VectorQuantization.Int8).Strict();
        return from supported in Fault.Unless(!available.IsEmpty, StorageReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Vector)))
               from spec in available.Find(candidate => candidate.Dimensions == embedding.Length)
                   .ToFin(Fault.Of(StorageReason.Invalid, (Row: typeof(TRow), Dimensions: available.Map(static candidate => candidate.Dimensions), embedding.Length)))
               from column in entity.Described(spec.Column.MemberName)
               from present in (!Filter.IsNull(spec.Column)).Predicate(Mapping)
               let vector = column.Value<TRow, Vector>()
               let query = new DataParameter { Value = new Vector(embedding), DataType = DataType.Udt, DbType = "vector" }
               let exactOp = PostgresSchema.Operators(spec.Metric).Exact
               let exact = $"({{0}} {exactOp} {{1}})"
               let exactForced = $"(({{0}} {exactOp} {{1}}) + 0.0)"
               let masked = $"{PostgresSchema.Masked(spec, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : exactOp)} {PostgresSchema.Masked(spec, "{1}")}"
               from tuning in Tuning(spec)
               let orderExpr = searchMode switch {
                   VectorSearchMode.Exact => exactForced,
                   VectorSearchMode.Approximate => masked,
               }
               select new Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>(db =>
                   from tuned in Tuned(db, tuning)
                   from found in IO.liftAsync(env => Kept(db, predicate)
                       .Where(present)
                       .OrderBy(StoreMapping.Compose(vector, cell => Sql.Expr<double>(orderExpr, cell, query)))
                       .Take(depth)
                       .Select(StoreMapping.Project(rowId, vector, (id, cell) => new { Row = id, Distance = Sql.Expr<double>(exact, cell, query) }))
                       .OrderBy(static hit => hit.Distance)
                       .ToArrayAsync(env.Token))
                   select toSeq(found).Map(hit => (hit.Row, SearchIndex.Similarity(spec.Metric, hit.Distance))));

        Fin<Seq<(string Name, string Expression)>> Tuning(SchemaSpec<TRow>.Vector spec)
            => (searchMode, spec.Kind) switch {
                (VectorSearchMode.Exact, VectorIndexKind.Hnsw or VectorIndexKind.IvfFlat) => Seq<(string Name, string Expression)>(),
                (VectorSearchMode.Approximate, VectorIndexKind.Hnsw) => Seq(
                    ("hnsw.ef_search", int.Clamp(depth, 40, 1000).ToString(CultureInfo.InvariantCulture)),
                    ("hnsw.iterative_scan", "'relaxed_order'")),
                (VectorSearchMode.Approximate, VectorIndexKind.IvfFlat) => Seq(
                    ("ivfflat.iterative_scan", "'relaxed_order'"),
                    ("ivfflat.probes", PostgresSchema.Probes(
                        SqlCheck.Regclass(PostgresSources.Qualified(entity, spec.Name)), SqlCheck.Regclass(PostgresSources.Named(entity).ToString()), depth))),
                (VectorSearchMode.Exact or VectorSearchMode.Approximate, VectorIndexKind.DiskAnn or VectorIndexKind.Flat)
                    => Fault.Of(StorageReason.Unsupported, (Mode: searchMode, spec.Kind)),
            };
    }

    private static IQueryable<TRow> Kept<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate) where TRow : class
        => predicate.Fold(db.GetTable<TRow>().TagQuery(nameof(QueryIndex)).AsQueryable(), static (rows, test) => rows.Where(test));

    private static IO<int> Tuned(DataConnection db, params Seq<(string Name, string Expression)> settings) {
        Seq<(string Name, string Expression)> all = settings.Add(("plan_cache_mode", "'force_custom_plan'"));
        string sets = string.Join(", ", all.Map(static setting => $"set_config({SqlCheck.Literal(setting.Name)}, ({setting.Expression})::text, true)"));
        return Run(db, $"SELECT {sets}");
    }

    // --- [NOTICES]

    protected override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => Execution.Direct(WatchSubscription.FromSource(channel, prefix, Sources.Notices.Listen(channel)));

    protected override Fin<Execution<Source<ChangeNotice>>> Follow(string subscriber, Seq<string> channels) {
        IO<string> Prepared(Option<ReplicationIdentity> established)
            => Opened(SqlAccess.Direct, None, db =>
                from connection in IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token)).Map(static open => (NpgsqlConnection)open)
                from direct in PostgresSources.VerifyDirect(connection, primary: true)
                from slot in Scalar<string>(db, $"SELECT {PostgresSources.Slot(Sources.Address, subscriber)}")
                from existing in IO.liftAsync(env => db.QueryToArrayAsync(
                    static row => row.IsDBNull(0) ? Option<string>.None : Some(row.GetString(0)),
                    "SELECT invalidation_reason FROM pg_replication_slots WHERE database = current_database() AND slot_name = @slot",
                    env.Token,
                    new DataParameter("slot", slot)))
                from intact in existing.Length > 0
                    ? existing[0].Match(
                        Some: reason => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (slot, Invalidation: reason))),
                        None: static () => unitIO)
                    : established.Match(
                        Some: prior => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (prior.Slot, Reason: "replication slot missing on reconnect"))),
                        None: () => IO.liftAsync(env => db.ExecuteAsync(
                                "WITH started AS MATERIALIZED (SELECT pg_create_logical_replication_slot(@slot, 'pgoutput', false, false, true)"
                                + " WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = @slot))"
                                + " SELECT pg_logical_emit_message(true, @slot, '') FROM started",
                                new { slot }, env.Token))
                            .Map(static _ => unit))
                select slot);

        return Sources.Address.Connections.Subscriber($"{Sources.Address.DatabaseSchema} {subscriber}")
            .Map(settings => Execution.Direct(IO.pure(PostgresFeed.Followed(
                established => IO.lift(() => new LogicalReplicationConnection(settings)).Transferring(connection =>
                    from opened in IO.liftAsync(env => connection.Open(env.Token).ToUnit())
                    from supported in IO.lift(PostgresAddress.ValidateServerVersion(connection.PostgreSqlVersion))
                    from slot in Prepared(established)
                    from system in IO.liftAsync(env => connection.IdentifySystem(env.Token))
                    let identity = new ReplicationIdentity(system.SystemId, system.Timeline, slot)
                    from same in guard<Error>(
                        established.ForAll(prior => prior == identity),
                        () => Fault.Of(StorageReason.Unavailable, (Expected: established, Actual: identity)))
                    from token in IO.token
                    select new PostgresFeed(connection, PostgresSources.Channel(Sources.Address), slot, identity, token)),
                channels.Distinct().Strict(),
                Faulted))));
    }

    protected override Fin<Execution<Option<long>>> Publish(string channel, string message) {
        string payload = $"{JsonSerializer.Serialize(channel)}\n{NoticePayload.Encoded(message, ChangeKind.Channel)}";
        return Session(SqlAccess.Write, (db, _) => IO
            .liftAsync(env => db.ExecuteAsync(
                "SELECT pg_notify(@channel, @payload), CASE WHEN current_setting('effective_wal_level') = 'logical'"
                + " THEN pg_logical_emit_message(true, @channel, @payload) END",
                new { channel = PostgresSources.Channel(Sources.Address), payload }, env.Token))
            .Map(static _ => Option<long>.None));
    }

    // --- [FAULTS]

    private static readonly HashMap<string, StorageReason> s_states = toHashMap(Seq<(StorageReason Reason, Seq<string> States)>(
            (StorageReason.Taken, [PostgresErrorCodes.UniqueViolation]),
            (StorageReason.PreconditionFailed, [PostgresErrorCodes.NotNullViolation, PostgresErrorCodes.RestrictViolation, PostgresErrorCodes.ForeignKeyViolation,
                PostgresErrorCodes.CheckViolation, PostgresErrorCodes.ExclusionViolation]),
            (StorageReason.Contended, [PostgresErrorCodes.SerializationFailure, PostgresErrorCodes.DeadlockDetected, PostgresErrorCodes.LockNotAvailable]),
            (StorageReason.TimedOut, [PostgresErrorCodes.QueryCanceled, PostgresErrorCodes.IdleSessionTimeout, "25P03", "25P04"]),
            (StorageReason.Unavailable, [PostgresErrorCodes.ReadOnlySqlTransaction, PostgresErrorCodes.ConfigurationLimitExceeded]),
            (StorageReason.SchemaBlocked, [PostgresErrorCodes.UndefinedTable, PostgresErrorCodes.UndefinedObject, PostgresErrorCodes.InvalidCatalogName]),
            (StorageReason.AccessDenied, [PostgresErrorCodes.InsufficientPrivilege, PostgresErrorCodes.InvalidAuthorizationSpecification, PostgresErrorCodes.InvalidPassword]),
            (StorageReason.Unsupported, [PostgresErrorCodes.FeatureNotSupported]))
        .Bind(static row => row.States.Map(state => (state, row.Reason))));

    internal static Error MapFault(Error error)
        => error.IsExpected
            ? error
            : error.Exception.Bind(Classified)
                .Map<Error>(found => Fault.Of(found.Reason, found.Subject, inner: error))
                .IfNone(error);

    private static Option<(StorageReason Reason, object Subject)> Classified(Exception thrown)
        => (thrown switch {
            PostgresException { SqlState: var state, IsTransient: var transient } => s_states.Find(state) || (transient ? Some(StorageReason.Unavailable) : Some(StorageReason.Invalid)),
            NpgsqlException { IsTransient: true } => Some(StorageReason.Unavailable),
            ExistingStreamIdCollisionException => Some(StorageReason.Taken),
            EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => Some(StorageReason.Conflict),
            EventDeserializationFailureException or UnknownEventTypeException => Some(StorageReason.Unreadable),
            NonExistentStreamException => Some(StorageReason.NotFound),
            SchemaMigrationException => Some(StorageReason.SchemaBlocked),
            _ => Option<StorageReason>.None,
        }).Map(reason => (Reason: reason, Subject: thrown is PostgresException server ? (object)(server.SqlState, server.TableName, server.ConstraintName) : thrown.GetType()))
            || Optional(thrown.InnerException).Bind(Classified);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class SearchSql {
    [Sql.Expression("({0} <@> to_bm25query({1}, {2}))", ServerSideOnly = true)]
    public static double Distance(string column, string text, string index) => throw new ServerSideOnlyException(nameof(Distance));

    [Sql.Expression("(to_tsvector({1}::regconfig, {0}) @@ phraseto_tsquery({1}::regconfig, {2})) IS TRUE",
        ServerSideOnly = true, IsPredicate = true, InlineParameters = true)]
    public static bool Holds(string column, string config, string phrase) => throw new ServerSideOnlyException(nameof(Holds));
}
