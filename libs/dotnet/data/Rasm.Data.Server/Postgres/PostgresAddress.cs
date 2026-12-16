using System.Buffers;
using System.Collections.Generic;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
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

public union PostgresSource(string, NpgsqlDataSource);

public union DecisionTarget(StreamKey, EventTagQuery);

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
        => new PostgresOp<Option<TState>>(Idempotent: true, PostgresRole.Read, (postgres, role) => postgres.Sources.Address.Identified(stream).Bind(_ => postgres.Evented(
            role,
            (_, session) => atVersion
                .Match(
                    None: () => IO.liftVAsync(env => stream.Switch(
                        guid: id => session.Events.FetchLatest<TState>(id, env.Token),
                        @string: text => session.Events.FetchLatest<TState>(text, env.Token))),
                    Some: version => IO.liftAsync(env => stream.Switch(
                        guid: id => session.Events.AggregateStreamAsync<TState>(id, version, token: env.Token),
                        @string: text => session.Events.AggregateStreamAsync<TState>(text, version, token: env.Token))))
                .Map(static state => Optional(state)))));

    public static Op<Option<StreamReceipt>> Decide<TState, TEvent>(DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide) where TState : class where TEvent : class
        => new PostgresOp<Option<StreamReceipt>>(Idempotent: false, PostgresRole.Pooled, (postgres, role) => (target switch {
            StreamKey stream => postgres.Sources.Address.Identified(stream),
            EventTagQuery => Fin.Succ(unit),
        }).Bind(_ => postgres.Evented(role, (_, session) =>
            from read in Written<TState>(session, target)
            from decided in IO.lift(() => decide(read.State))
            from built in IO.lift(() => PostgresInterpreter.Built(session, decided, []))
            from appended in when(built is not [], IO.lift(() => read.Append(built)))
            from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
            select toSeq(built).Last.Map(PostgresInterpreter.Receipt))));

    public static Op<Unit> WaitForProjections(long highWaterSequence, NodaTime.Duration timeout)
        => new PostgresOp<Unit>(Idempotent: true, PostgresRole.Direct, (postgres, role) => postgres.Statement(role, held =>
            from waited in IO.liftAsync(env => postgres.Sources.Events.WaitForProjectionsAsync(
                new EventStorePosition(null, null, highWaterSequence),
                [.. postgres.Sources.Address.AsyncProjections],
                timeout.ToTimeSpan(),
                env.Token))
            from reached in guard<Error>(waited.Reached, () => Fault.Of(DataReason.Unavailable, (highWaterSequence, waited.Status)))
            from noted in postgres.Noted(held.Connection)
            select noted));

    public static Op<Unit> RebuildProjection<TProjection>() where TProjection : IProjectionSource<IDocumentOperations, IQuerySession>
        => new PostgresOp<Unit>(Idempotent: true, PostgresRole.Direct, static (postgres, role) => postgres.Statement(role, held => postgres.Sources.Daemon
            .Match(
                Some: static coordinator => IO.lift(coordinator.DaemonForMainDatabase).Bind(Rebuilt<TProjection>),
                None: () => use(IO.liftVAsync(() => postgres.Sources.Events.BuildProjectionDaemonAsync())).Bind(Rebuilt<TProjection>).Bracket())
            .Bind(_ => postgres.Noted(held.Connection))));

    internal Fin<Unit> Identified(StreamKey stream)
        => Fault.Unless(stream.IsGuid == (StreamIdentity is StreamIdentity.AsGuid), DataReason.Invalid, (Stream: stream, Identity: StreamIdentity));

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

    private static IO<Unit> Rebuilt<TProjection>(IProjectionDaemon daemon) => IO.liftAsync(env => daemon.RebuildProjectionAsync(typeof(TProjection), env.Token).ToUnit());

    // --- [REPLICAS]

    public static Op<NpgsqlLogSequenceNumber> CurrentLsn()
        => new PostgresOp<NpgsqlLogSequenceNumber>(Idempotent: true, PostgresRole.Direct, static (postgres, role) => postgres.Statement(
            role,
            static held => PostgresInterpreter.Position(held.Connection)));

    public static Op<Unit> WaitForLsn(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout)
        => new PostgresOp<Unit>(Idempotent: true, PostgresRole.Read, (postgres, role) => Fault
            .Unless(timeout >= NodaTime.Duration.FromMilliseconds(1), DataReason.Invalid, (Lsn: lsn, Timeout: timeout))
            .Bind(_ => postgres.Statement(role, held => when(postgres.Sources.Replicated, PostgresInterpreter.Reached(held.Connection, lsn, timeout, ["success"])).As())));

    // --- [TABLES]

    public static Op<Unit> Repack<T>(RepackMode mode) where T : class
        => new PostgresOp<Unit>(Idempotent: true, PostgresRole.Direct, (postgres, _) => postgres.Locked(held =>
            from watched in PostgresInterpreter.Scalar<bool>(
                held.Connection,
                """
                SELECT EXISTS (
                    SELECT 1 FROM pg_stat_activity
                    WHERE datname = current_database() AND backend_type = 'client backend' AND backend_xmin IS NOT NULL AND pid <> pg_backend_pid())
                """)
            from unseen in guard<Error>(mode is RepackMode.Exclusive || !watched, () => Fault.Of(DataReason.Unavailable, (Row: typeof(T), Mode: mode)))
            from packed in PostgresInterpreter.Executed(held.Connection, $"REPACK ({mode switch {
                RepackMode.Concurrent => "CONCURRENTLY, ANALYZE",
                RepackMode.Exclusive => "ANALYZE",
            }}) {PostgresSources.Named(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T)))}")
            select unit));

    public static Op<long> CopyJson<T>(Stream destination, Option<Filter<T>> where = default) where T : class
        => new PostgresOp<long>(Idempotent: true, PostgresRole.Read, (postgres, role) => where
            .Traverse(filter => filter.Predicate(postgres.Sources.Mapping))
            .As()
            .Bind(predicate => postgres.Statement(role, held => useAsync(IO.liftAsync(env => held.Connection.BeginTextExportAsync(
                    $"COPY ({predicate.Fold(held.Rows.GetTable<T>().AsQueryable(), static (rows, filter) => rows.Where(filter)).InlineParameters().ToSqlQuery().Sql}) "
                        + "TO STDOUT (FORMAT json)",
                    env.Token)))
                .Bind(rows => Copied(rows.BaseStream, destination))
                .Bracket())));

    public static Op<Seq<(Option<T> Old, T New)>> UpsertReturning<T>(Seq<T> rows, Seq<ColumnRef<T>> conflictColumns, ConflictAction onConflict) where T : class
        => new PostgresOp<Seq<(Option<T> Old, T New)>>(Idempotent: false, PostgresRole.Pooled, (postgres, role) =>
            from entity in Fin.Succ(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T)))
            from keys in PostgresSources.Columns(entity, conflictColumns)
            from stated in Fault.Unless(!keys.IsEmpty, DataReason.Invalid, (Row: typeof(T), ConflictColumns: conflictColumns))
            from plan in postgres.Transacted(role, held => PostgresSources
                .Upserts(entity, rows, keys, onConflict switch {
                    ConflictAction.Update => PostgresSources.Overwriting,
                    ConflictAction.Select => static _ => "DO SELECT",
                })
                .MapM(statement => Paired<T>(held.Rows, keys, statement))
                .Map(static chunks => chunks.Flatten()))
            select plan);

    private static IO<long> Copied(Stream source, Stream destination)
        => use(static () => MemoryPool<byte>.Shared.Rent(ushort.MaxValue))
            .Bind(chunk => +Monad.recur<IO, long, long>(0L, count =>
                from read in IO.liftVAsync(env => source.ReadAsync(chunk.Memory, env.Token))
                from written in IO.liftVAsync(env => destination.WriteAsync(chunk.Memory[..read], env.Token).ToUnit())
                select read is 0 ? Next.Done<long, long>(count) : Next.Loop<long, long>(count + chunk.Memory.Span[..read].Count((byte)'\n'))))
            .Bracket();

    private static IO<Seq<(Option<T> Old, T New)>> Paired<T>(DataConnection rows, Seq<ColumnDescriptor> keys, (string Sql, DataParameter[] Cells) statement) where T : class
        => from found in useAsync(IO.liftAsync(env => rows.ExecuteReaderAsync(
                   $"""
                   WITH written AS ({statement.Sql} RETURNING WITH (OLD AS o, NEW AS n) o.{PostgresSources.Quote(keys[0].ColumnName)} IS NOT NULL AS existed, o AS was, n AS now)
                   SELECT half.fresh, (half.side).* FROM written CROSS JOIN LATERAL (VALUES (false, was), (true, now)) AS half(fresh, side) WHERE half.fresh OR existed
                   """,
                   env.Token,
                   statement.Cells)))
               .Bind(reader => IO.liftVAsync(env => reader.QueryToAsyncEnumerable<T>()
                   .Select(row => (Fresh: reader.Reader is { } open && open.GetFieldValue<bool>(0), Row: row))
                   .ToArrayAsync(env.Token)))
               .Bracket()
           let old = toHashMap(toSeq(found).Filter(static half => !half.Fresh).Map(half => (PostgresSources.Keyed(keys, half.Row), half.Row)))
           select toSeq(found).Filter(static half => half.Fresh).Map(half => (old.Find(PostgresSources.Keyed(keys, half.Row)), half.Row));

    // --- [LIFECYCLE]

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => PostgresSources.Open(this, now).Map(StoreInterpreter (sources) => new PostgresInterpreter(now, sources, None));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record PostgresOp<T>(bool Idempotent, PostgresRole Role, Func<PostgresInterpreter, PostgresRole, Fin<IO<IO<T>>>> Planned) : Op<T> {
    protected override bool IsIdempotent => Idempotent;

    protected override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => target is PostgresInterpreter postgres
            ? PostgresInterpreter.Admitted(Role, scope).Bind(_ => Planned(postgres, Role))
            : Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Result: typeof(T)));
}
