using System.Buffers;
using System.Collections.Generic;
using System.Data;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB;
using LinqToDB.Data;
using Marten;
using Marten.Events;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RepackMode {
    Concurrent,
    Exclusive,
}

public enum ConflictAction {
    Update,
    Select,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union PostgresSource(string, NpgsqlDataSource) {
    internal string Stated
        => this switch {
            NpgsqlDataSource held => held.ConnectionString,
            string connection => connection,
        };
}

public readonly union DecisionTarget(StreamKey, EventTagQuery);

public sealed record PostgresConnections(PostgresSource Direct, Option<PostgresSource> Pooled = default, Option<PostgresSource> Read = default);

public sealed record PostgresLimits {
    public NodaTime.Duration Statement { get; init; } = NodaTime.Duration.FromSeconds(30);

    public NodaTime.Duration Lock { get; init; } = NodaTime.Duration.FromSeconds(5);

    public NodaTime.Duration IdleInTransaction { get; init; } = NodaTime.Duration.FromSeconds(30);

    public NodaTime.Duration Transaction { get; init; } = NodaTime.Duration.FromMinutes(1);
}

public sealed record PostgresAddress(PostgresConnections Connections) : StoreAddress {

    // --- [STORE]

    public Option<StoreSchema> Schema { get; init; }

    public string DatabaseSchema { get; init; } = "store";

    public Option<string> ApplicationRole { get; init; }

    public PostgresLimits Limits { get; init; } = new();

    public Option<JsonSerializerOptions> JsonOptions { get; init; }

    // --- [EVENTS]

    public StreamIdentity StreamIdentity { get; init; }

    public Seq<Type> EventTypes { get; init; }

    public Seq<Func<IEventStoreOptions, ITagTypeRegistration>> EventTagTypes { get; init; }

    public Seq<(IProjectionSource<IDocumentOperations, IQuerySession> Projection, ProjectionLifecycle Lifecycle)> Projections { get; init; }

    public Option<DaemonMode> Daemon { get; init; }

    internal Seq<Type> AsyncProjections => Projections.Filter(static row => row.Lifecycle is ProjectionLifecycle.Async).Map(static row => row.Projection.GetType());

    public static Op<Option<TState>> Aggregate<TState>(StreamKey stream, Option<long> atVersion = default) where TState : class
        => new EngineOp<PostgresInterpreter, Option<TState>>(Idempotent: true, (postgres, scope) => postgres.Sources.Address.Identified(stream).Bind(_ => postgres.Evented(
            SqlAccess.Read,
            (_, session) => atVersion
                .Match(
                    Some: version => IO.liftAsync(env => stream.Switch(
                        guid: id => session.Events.AggregateStreamAsync<TState>(id, version, token: env.Token),
                        @string: text => session.Events.AggregateStreamAsync<TState>(text, version, token: env.Token))),
                    None: () => IO.liftVAsync(env => stream.Switch(
                        guid: id => session.Events.FetchLatest<TState>(id, env.Token),
                        @string: text => session.Events.FetchLatest<TState>(text, env.Token))))
                .Map(static state => Optional(state)),
            scope)));

    public static Op<Option<StreamReceipt>> Decide<TState, TEvent>(DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide) where TState : class where TEvent : class
        => new EngineOp<PostgresInterpreter, Option<StreamReceipt>>(Idempotent: false, (postgres, scope) => (target switch {
            StreamKey stream => postgres.Sources.Address.Identified(stream),
            EventTagQuery => unit,
        }).Bind(_ => postgres.Evented(SqlAccess.Write, (_, session) => Decided(session, target, decide), scope)));

    public static Op<Unit> WaitForProjections(long highWaterSequence, NodaTime.Duration timeout)
        => new EngineOp<PostgresInterpreter, Unit>(Idempotent: true, (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) =>
                from waited in IO.liftAsync(env => postgres.Sources.Events.WaitForProjectionsAsync(
                    new EventStorePosition(DatabaseIdentifier: null, TenantId: null, highWaterSequence),
                    [.. postgres.Sources.Address.AsyncProjections],
                    timeout.ToTimeSpan(),
                    env.Token))
                from reached in guard<Error>(waited.Reached, () => Fault.Of(DataReason.Unavailable, (highWaterSequence, waited.Status)))
                from noted in postgres.Noted(db)
                select noted,
            scope: scope));

    public static Op<Unit> RebuildProjection<TProjection>() where TProjection : IProjectionSource<IDocumentOperations, IQuerySession>
        => new EngineOp<PostgresInterpreter, Unit>(Idempotent: true, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) => postgres.Sources.Daemon
                .Match(
                    Some: static coordinator => IO.lift(coordinator.DaemonForMainDatabase).Bind(Rebuilt<TProjection>),
                    None: () => use(IO.liftVAsync(() => postgres.Sources.Events.BuildProjectionDaemonAsync())).Bind(Rebuilt<TProjection>).Bracket())
                .Bind(_ => postgres.Noted(db)),
            scope: scope));

    internal Fin<Unit> Identified(StreamKey stream)
        => Fault.Unless(stream.IsGuid == (StreamIdentity is StreamIdentity.AsGuid), DataReason.Invalid, (Stream: stream, Identity: StreamIdentity));

    private static IO<Option<StreamReceipt>> Decided<TState, TEvent>(IDocumentSession session, DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide)
        where TState : class where TEvent : class
        => from read in Written<TState>(session, target)
           from decided in IO.lift(() => decide(read.State))
           from built in IO.lift(() => PostgresInterpreter.Built(session, decided, []))
           from appended in when(built is not [], IO.lift(() => read.Append(built)))
           from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
           select toSeq(built).Last.Map(PostgresInterpreter.Receipt);

    private static IO<(Option<TState> State, Action<IEnumerable<object>> Append)> Written<TState>(IDocumentSession session, DecisionTarget target) where TState : class
        => target switch {
            StreamKey stream => IO
                .liftAsync(env => stream.Switch(
                    guid: id => session.Events.FetchForWriting<TState>(id, env.Token),
                    @string: text => session.Events.FetchForWriting<TState>(text, env.Token)))
                .Map(static writing => (State: Optional(writing.Aggregate), Append: (Action<IEnumerable<object>>)writing.AppendMany)),
            EventTagQuery query => IO
                .liftAsync(env => session.Events.FetchForWritingByTags<TState>(query, env.Token))
                .Map(static boundary => (State: Optional(boundary.Aggregate), Append: (Action<IEnumerable<object>>)boundary.AppendMany)),
        };

    private static IO<Unit> Rebuilt<TProjection>(IProjectionDaemon daemon) => IO.liftAsync(env => daemon.RebuildProjectionAsync<TProjection>(env.Token).ToUnit());

    // --- [REPLICAS]

    public static Op<NpgsqlLogSequenceNumber> CurrentLsn()
        => new EngineOp<PostgresInterpreter, NpgsqlLogSequenceNumber>(Idempotent: true, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            static (db, _) => PostgresInterpreter.Position(db),
            scope: scope));

    public static Op<Unit> WaitForLsn(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout)
        => new EngineOp<PostgresInterpreter, Unit>(Idempotent: true, (postgres, scope) => Fault
            .Unless(timeout >= NodaTime.Duration.FromMilliseconds(1), DataReason.Invalid, (Lsn: lsn, Timeout: timeout))
            .Bind(_ => postgres.Session(
                SqlAccess.Read,
                (db, _) => when(postgres.Sources.Replicated, PostgresInterpreter.Reached(db, lsn, timeout, ["success"])).As(),
                scope: scope)));

    // --- [TABLES]

    public static Op<Unit> Repack<T>(RepackMode mode) where T : class
        => new EngineOp<PostgresInterpreter, Unit>(Idempotent: true, (postgres, scope) => postgres.Locked(
            (db, _) =>
                from watched in IO.liftAsync(env => db.ExecuteAsync<bool>(
                    """
                    SELECT EXISTS (
                        SELECT 1 FROM pg_stat_activity
                        WHERE datname = current_database() AND backend_type = 'client backend' AND backend_xmin IS NOT NULL AND pid <> pg_backend_pid())
                    """,
                    env.Token))
                from unseen in guard<Error>(mode is RepackMode.Exclusive || !watched, () => Fault.Of(DataReason.Unavailable, (Row: typeof(T), Mode: mode)))
                from packed in IO.liftAsync(env => db.ExecuteAsync(
                    $"REPACK ({mode switch {
                        RepackMode.Concurrent => "CONCURRENTLY, ANALYZE",
                        RepackMode.Exclusive => "ANALYZE",
                    }}) {PostgresSources.Named(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T)))}",
                    env.Token))
                select unit,
            scope));

    public static Op<long> CopyJson<T>(Stream destination, Option<Filter<T>> where = default) where T : class
        => new EngineOp<PostgresInterpreter, long>(Idempotent: true, (postgres, scope) => where
            .Traverse(filter => filter.Predicate(postgres.Sources.Mapping))
            .As()
            .Bind(predicate => postgres.Session(
                SqlAccess.Read,
                (db, _) => Exported(db, predicate.Fold(db.GetTable<T>().AsQueryable(), static (rows, filter) => rows.Where(filter)), destination),
                scope: scope)));

    public static Op<Seq<(Option<T> Old, T New)>> UpsertReturning<T>(Seq<T> rows, Seq<ColumnRef<T>> conflictColumns, ConflictAction onConflict) where T : class
        => new EngineOp<PostgresInterpreter, Seq<(Option<T> Old, T New)>>(Idempotent: false, (postgres, scope) =>
            from keys in PostgresSources.Columns(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T)), conflictColumns)
            from stated in Fault.Unless(!keys.IsEmpty, DataReason.Invalid, (Row: typeof(T), ConflictColumns: conflictColumns))
            from plan in postgres.Session(
                SqlAccess.Write,
                (db, _) => Returned(db, new Upsert<T>(db, conflictColumns.Map(static column => column.MemberName)), rows, onConflict, PostgresSources.Quote(keys[0].ColumnName)),
                Some(IsolationLevel.ReadCommitted),
                scope)
            select plan);

    private static IO<long> Exported<T>(DataConnection db, IQueryable<T> rows, Stream destination) where T : class
        => (from connection in IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token)).Map(static open => (NpgsqlConnection)open)
            from exported in useAsync(IO.liftAsync(env => connection.BeginTextExportAsync($"COPY ({rows.InlineParameters().ToSqlQuery().Sql}) TO STDOUT (FORMAT json)", env.Token)))
            from count in Copied(exported.BaseStream, destination)
            select count).Bracket();

    private static IO<long> Copied(Stream source, Stream destination)
        => use(static () => MemoryPool<byte>.Shared.Rent(ushort.MaxValue))
            .Bind(chunk => +Monad.recur(0L, count =>
                from read in IO.liftVAsync(env => source.ReadAsync(chunk.Memory, env.Token))
                from written in IO.liftVAsync(env => destination.WriteAsync(chunk.Memory[..read], env.Token).ToUnit())
                select read is 0 ? Next.Done<long, long>(count) : Next.Loop<long, long>(count + chunk.Memory.Span[..read].Count((byte)'\n'))))
            .Bracket();

    private static IO<Seq<(Option<T> Old, T New)>> Returned<T>(DataConnection db, Upsert<T> upsert, Seq<T> rows, ConflictAction onConflict, string key) where T : class
        => upsert
            .Into(
                rows,
                onConflict switch {
                    ConflictAction.Update => upsert.Overwriting,
                    ConflictAction.Select => "DO SELECT",
                },
                nameof(UpsertReturning))
            .MapM(statement => useAsync(IO.liftAsync(env => db.ExecuteReaderAsync(
                    $"""
                    WITH written AS ({statement.Sql} RETURNING WITH (OLD AS o, NEW AS n) o.{key} IS NOT NULL AS existed, o AS was, n AS now),
                        numbered AS (SELECT row_number() OVER () AS place, written.* FROM written)
                    SELECT place AS _place, half.fresh AS _fresh, (half.side).*
                    FROM numbered CROSS JOIN LATERAL (VALUES (false, was), (true, now)) AS half(fresh, side) WHERE half.fresh OR existed
                    """,
                    env.Token,
                    statement.Cells)))
                .Bind(Halves<T>)
                .Bracket())
            .Map(static chunks => chunks.Flatten());

    private static IO<Seq<(Option<T> Old, T New)>> Halves<T>(DataReaderAsync reader) where T : class
        => IO
            .lift(Optional(reader.Reader).ToFin(Fault.Of(DataReason.Invalid, typeof(T))))
            .Bind(open => IO.liftVAsync(env => reader.QueryToAsyncEnumerable<T>()
                .Select(row => (Place: open.GetFieldValue<long>(0), Fresh: open.GetFieldValue<bool>(1), Row: row))
                .ToArrayAsync(env.Token)))
            .Map(static halves => toSeq(halves.Where(static half => half.Fresh).GroupJoin(
                    halves.Where(static half => !half.Fresh),
                    static fresh => fresh.Place,
                    static old => old.Place,
                    static (fresh, old) => (toSeq(old).Head.Map(static half => half.Row), fresh.Row)))
                .Strict());

    // --- [LIFECYCLE]

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => PostgresSources.Open(this, now).Map(StoreInterpreter (sources) => new PostgresInterpreter(now, sources, None));
}
