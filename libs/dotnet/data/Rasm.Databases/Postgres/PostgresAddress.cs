using System.Collections.Generic;
using System.Data;
using System.Data.Common;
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
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RepackMode {
    Concurrent,
    Exclusive,
}

public enum ConflictAction {
    Update,
    Select,
}

public enum WalPosition {
    StandbyReplay,
    StandbyWrite,
    StandbyFlush,
    PrimaryFlush,
}

public readonly union PostgresSource(string, NpgsqlDataSource);

public readonly union DecisionTarget(StreamKey, EventTagQuery);

internal sealed record WalFence(long SystemId, int TimelineId, NpgsqlLogSequenceNumber Lsn);

public sealed record PostgresConnections(PostgresSource Direct, Option<PostgresSource> Pooled = default, Option<PostgresSource> Read = default) {
    public Option<string> Replication { get; init; }
    public Schedule Reconnect { get; init; } = Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30));

    internal Fin<string> Subscriber(string application)
        => (Replication || Direct switch { string connection => Some(connection), NpgsqlDataSource or null => Option<string>.None })
            .ToFin(Fault.Of(StorageReason.Invalid, (Member: nameof(Replication), Direct: typeof(NpgsqlDataSource))))
            .Bind(connection => Try.lift(() => new NpgsqlConnectionStringBuilder(connection) { ApplicationName = application }).Run()
                .MapFail(error => Fault.Of(StorageReason.Invalid, nameof(Replication), inner: error)))
            .Map(static settings => settings.Host?.Contains(',', StringComparison.Ordinal) is true
                ? new NpgsqlConnectionStringBuilder(settings.ConnectionString) { TargetSessionAttributes = "primary" }.ConnectionString
                : settings.ConnectionString);
}

public sealed record PostgresLimits {
    public NodaTime.Duration Statement { get; init; } = NodaTime.Duration.FromSeconds(30);
    public NodaTime.Duration Lock { get; init; } = NodaTime.Duration.FromSeconds(5);
    public NodaTime.Duration IdleInTransaction { get; init; } = NodaTime.Duration.FromSeconds(30);
    public NodaTime.Duration Transaction { get; init; } = NodaTime.Duration.FromMinutes(1);
    public long MinimumMaintenanceBytes { get; init; } = 1 << 20;
    public int MaximumWastePercent { get; init; } = 50;
    public int HotFillFactor { get; init; } = 70;
    public int HotVacuumThreshold { get; init; } = 1000;
    public int AppendVacuumThreshold { get; init; } = 100_000;
    public Option<int> HnswSearchCandidates { get; init; }
    public bool StrictHnswOrder { get; init; }
    public Option<int> IvfProbes { get; init; }
}

public sealed record PostgresAddress(PostgresConnections Connections) : StoreAddress, IHostedStoreAddress {
    private const int MinimumServerMajor = 19;

    private static readonly Marten.Services.OpenTelemetryOptions s_events = new();

    public Option<StoreSchema> Schema { get; init; }
    public string DatabaseSchema { get; init; } = "store";
    public Option<string> ApplicationRole { get; init; }
    public PostgresLimits Limits { get; init; } = new();
    public Option<JsonSerializerOptions> JsonOptions { get; init; }
    public Option<Action<NpgsqlDataSourceBuilder, SqlAccess>> ConfigureDataSource { get; init; }
    public Option<TimeProvider> Clock { get; init; }
    public bool ServerClock { get; init; } = true;
    internal Option<ILoggerFactory> Loggers { get; init; }

    public StreamIdentity StreamIdentity { get; init; }
    public Seq<Type> EventTypes { get; init; }
    public Seq<Func<IEventStoreOptions, ITagTypeRegistration>> EventTagTypes { get; init; }
    public Seq<(IProjectionSource<IDocumentOperations, IQuerySession> Projection, ProjectionLifecycle Lifecycle)> Projections { get; init; }
    public Option<DaemonMode> Daemon { get; init; }

    internal string Channel => PostgresSources.Bounded($"{DatabaseSchema}.notices");
    internal Option<DaemonMode> Coordinator => Daemon.Filter(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold);
    internal Seq<Type> AsyncProjections => Projections.Filter(static row => row.Lifecycle is ProjectionLifecycle.Async).Map(static row => row.Projection.GetType());
    TelemetryPlan IHostedStoreAddress.Telemetry => new([s_events.ActivitySource.Name], [s_events.Meter.Name], Postgres: true);

    // --- [CONNECTION]

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with { Loggers = Optional(provider.GetService<ILoggerFactory>()) };

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => PostgresSources.Open(this, now).Map(StoreInterpreter (sources) => new PostgresInterpreter(now, sources, None));

    internal NpgsqlDataSource DataSource(string connection, SqlAccess access) {
        string name = $"{DatabaseSchema} {access}";
        NpgsqlConnectionStringBuilder defaults = new() {
            ApplicationName = name,
            KeepAlive = access is SqlAccess.Direct ? 30 : 0,
            MaxAutoPrepare = access is SqlAccess.Write ? 0 : 64,
        };
        NpgsqlDataSourceBuilder builder = new($"{defaults.ConnectionString};{connection}") { Name = name };
        _ = builder.UseVector();
        _ = builder.UseNodaTime().UsePhysicalConnectionInitializer(
            static opened => _ = ValidateServerVersion(opened.PostgreSqlVersion).ThrowIfFail(),
            static opened => ValidateServerVersion(opened.PostgreSqlVersion).Match(
                Succ: static _ => Task.CompletedTask,
                Fail: static error => Task.FromException(error.ToException())));
        _ = JsonOptions.Iter(options => builder.ConfigureJsonOptions(options));
        _ = Loggers.Iter(loggers => builder.UseLoggerFactory(loggers));
        _ = ConfigureDataSource.Iter(configure => configure(builder, access));
        return builder.Build();
    }

    public static Fin<Unit> ValidateServerVersion(Version actual)
        => Fault.Unless(actual.Major >= MinimumServerMajor, StorageReason.Unsupported, (ServerVersion: actual, MinimumMajor: MinimumServerMajor));

    // --- [EVENTS]

    public static Operation<Option<TState>> Aggregate<TState>(StreamKey stream, Option<long> atVersion = default) where TState : class
        => Operation.For<PostgresInterpreter, Option<TState>>(Replay.Idempotent, (postgres, scope) => postgres.Evented(
            SqlAccess.Read,
            (_, session, _) => atVersion.Match(
                Some: version => IO.liftAsync(env => stream.Switch(state: (session.Events, Version: version, env.Token),
                    guid: static (state, id) => state.Events.AggregateStreamAsync<TState>(id, state.Version, token: state.Token),
                    @string: static (state, key) => state.Events.AggregateStreamAsync<TState>(key, state.Version, token: state.Token))),
                None: () => IO.liftVAsync(env => stream.Switch(state: (session.Events, env.Token),
                    guid: static (state, id) => state.Events.FetchLatest<TState>(id, state.Token),
                    @string: static (state, key) => state.Events.FetchLatest<TState>(key, state.Token))))
                .Map(Optional),
            stream,
            scope));

    public static Operation<bool> StreamLatestJson<TState>(StreamKey stream, Stream destination) where TState : class
        => Operation.For<PostgresInterpreter, bool>(Replay.Once, (postgres, scope) => postgres.Evented(SqlAccess.Read,
            (_, session, _) => IO.liftAsync(env => stream.Switch(state: (session.Events, Destination: destination, env.Token),
                guid: static (state, id) => state.Events.StreamLatestJson<TState>(id, state.Destination, state.Token),
                @string: static (state, key) => state.Events.StreamLatestJson<TState>(key, state.Destination, state.Token))), stream, scope));

    public static Operation<Option<StreamReceipt>> Decide<TState, TEvent>(DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide)
        where TState : class where TEvent : class
        => Operation.For<PostgresInterpreter, Option<StreamReceipt>>(Replay.Atomic, (postgres, scope) => postgres.Evented(
            SqlAccess.Write,
            (_, session, at) => Decided(session, target, decide, at),
            target switch { StreamKey stream => Some(stream), EventTagQuery or null => None },
            scope));

    public static Operation<Unit> WaitForProjections(long highWaterSequence, NodaTime.Duration timeout)
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) =>
                from waited in IO.liftAsync(env => postgres.Sources.Events.WaitForProjectionsAsync(
                    new EventStorePosition(DatabaseIdentifier: null, TenantId: null, highWaterSequence), [.. postgres.Sources.Address.AsyncProjections],
                    timeout.ToTimeSpan(), env.Token))
                from reached in guard<Error>(waited.Reached, () => Fault.Of(StorageReason.Unavailable, (highWaterSequence, waited.Status)))
                from noted in postgres.Noted(db)
                select noted,
            scope: scope));

    public static Operation<Unit> RebuildProjection<TProjection>() where TProjection : IProjectionSource<IDocumentOperations, IQuerySession>
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) => postgres.Sources.Daemon
                .Match(
                    Some: static coordinator => IO.lift(coordinator.DaemonForMainDatabase).Bind(Rebuilt<TProjection>),
                    None: () => use(IO.liftVAsync(() => postgres.Sources.Events.BuildProjectionDaemonAsync())).Bind(Rebuilt<TProjection>).Bracket())
                .Bind(_ => postgres.Noted(db)),
            scope: scope));

    internal Fin<Unit> Identified(StreamKey stream) => Fault.Unless(stream.IsGuid == (StreamIdentity is StreamIdentity.AsGuid), StorageReason.Invalid, (Stream: stream, Identity: StreamIdentity));

    private static IO<Option<StreamReceipt>> Decided<TState, TEvent>(IDocumentSession session, DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide,
        Instant at) where TState : class where TEvent : class
        => from read in target switch {
            StreamKey stream => IO
                .liftAsync(env => stream.Switch(state: (session.Events, env.Token),
                    guid: static (state, id) => state.Events.FetchForWriting<TState>(id, state.Token),
                    @string: static (state, key) => state.Events.FetchForWriting<TState>(key, state.Token)))
                .Map<(Option<TState> State, Action<IEnumerable<object>> Append)>(static writing => (Optional(writing.Aggregate), writing.AppendMany)),
            EventTagQuery query => IO
                .liftAsync(env => session.Events.FetchForWritingByTags<TState>(query, env.Token))
                .Map<(Option<TState> State, Action<IEnumerable<object>> Append)>(static boundary => (Optional(boundary.Aggregate), boundary.AppendMany)),
            null => IO.fail<(Option<TState> State, Action<IEnumerable<object>> Append)>(Fault.Of(StorageReason.Invalid, nameof(target))),
        }
           from decided in IO.lift(decide(read.State))
           from built in IO.lift(() => PostgresInterpreter.Built(session, decided, [], at))
           from appended in when(built is not [], IO.lift(() => read.Append(built)))
           from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
           select toSeq(built).Last.Map(PostgresInterpreter.Receipt);

    private static IO<Unit> Rebuilt<TProjection>(IProjectionDaemon daemon) => IO.liftAsync(env => daemon.RebuildProjectionAsync<TProjection>(env.Token).ToUnit());

    // --- [REPLICAS]

    public static Operation<NpgsqlLogSequenceNumber> CurrentLsn()
        => Operation.For<PostgresInterpreter, NpgsqlLogSequenceNumber>(Replay.Idempotent, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct, static (db, _) => PostgresInterpreter.Position(db), scope: scope));

    public static Operation<Unit> WaitForLsn(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position = WalPosition.StandbyReplay)
        => Operation.For<PostgresInterpreter, Unit>(Replay.Once, (postgres, scope) => Fault
            .Unless(timeout.TotalMilliseconds is >= 1d and <= int.MaxValue && Enum.IsDefined(position), StorageReason.Invalid, (Lsn: lsn, Timeout: timeout, Position: position))
            .Bind(_ => postgres.WaitForPosition(lsn, timeout, position, scope)));

    // --- [TABLES]

    public static Operation<Unit> Repack<T>(RepackMode mode) where T : class
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, (postgres, scope) => postgres.Locked(
            (db, _) =>
                from watched in mode switch {
                    RepackMode.Exclusive => IO.pure(value: false),
                    RepackMode.Concurrent => PostgresInterpreter.Scalar<bool>(
                        db,
                        "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND backend_type = 'client backend'"
                        + " AND backend_xmin IS NOT NULL AND pid <> pg_backend_pid())"),
                }
                from unseen in guard<Error>(!watched, () => Fault.Of(StorageReason.Unavailable, (Row: typeof(T), Mode: mode)))
                let table = PostgresSources.Named(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T))).ToString()
                from targets in IO.liftAsync(env => db.QueryToArrayAsync<string>(
                    "SELECT oid::regclass::text FROM pg_class WHERE oid = to_regclass(@table) AND relkind = 'r'"
                    + " UNION SELECT relid::regclass::text FROM pg_partition_tree(to_regclass(@table)) WHERE isleaf",
                    env.Token,
                    new DataParameter("table", table)))
                from present in guard<Error>(targets.Length > 0, () => Fault.Of(StorageReason.SchemaBlocked, (Row: typeof(T), Table: table)))
                let options = mode switch { RepackMode.Concurrent => "CONCURRENTLY, ANALYZE", RepackMode.Exclusive => "ANALYZE" }
                from packed in toSeq(targets).MapM(target => PostgresInterpreter.Run(db, $"REPACK ({options}) {target}"))
                select unit,
            scope));

    public static Operation<Seq<(Option<T> Old, T New)>> UpsertReturning<T>(Seq<T> rows, Seq<ColumnRef<T>> conflictColumns = default,
        ConflictAction onConflict = ConflictAction.Update) where T : class
        => Operation.For<PostgresInterpreter, Seq<(Option<T> Old, T New)>>(Replay.Atomic, (postgres, scope) => {
            EntityDescriptor entity = postgres.Sources.Mapping.GetEntityDescriptor(typeof(T));
            Fin<Seq<ColumnDescriptor>> columns = conflictColumns.IsEmpty ? entity.PrimaryKey : conflictColumns.Traverse(entity.Described).As();
            return from keys in columns
                   from stated in Fault.Unless(!keys.IsEmpty && !keys.Exists(static key => key.SkipOnInsert)
                       && keys.Map(static key => key.ColumnName).ToFrozenSet(StringComparer.Ordinal).Count == keys.Count && Enum.IsDefined(onConflict),
                       StorageReason.Invalid, (Row: typeof(T), ConflictColumns: conflictColumns, OnConflict: onConflict))
                   from plan in postgres.Session(SqlAccess.Write, (db, _) => Returned(db, rows, keys, onConflict), Some(IsolationLevel.ReadCommitted), scope)
                   select plan;
        });

    private static IO<Seq<(Option<T> Old, T New)>> Returned<T>(DataConnection db, Seq<T> rows, Seq<ColumnDescriptor> keys, ConflictAction action) where T : class {
        Upsert<T> upsert = new(db, keys);
        Option<string> update = action switch {
            ConflictAction.Select => None,
            ConflictAction.Update => upsert.Overwriting,
        };
        return update.Match(
                Some: clause => upsert
                    .Into(rows, Some(clause), operation: nameof(UpsertReturning))
                    .MapM(statement => Updated<T>(db, statement.Sql, statement.Cells)),
                None: () => upsert
                    .Into(rows, Some("DO SELECT"), Some("RETURNING WITH (OLD AS o, NEW AS n) o IS DISTINCT FROM NULL AS _existed, n.*"), nameof(UpsertReturning))
                    .MapM(statement => ReadRows<T, (Option<T> Old, T New)>(
                        db, statement.Sql, statement.Cells, static (open, row) => (open.GetFieldValue<bool>(0) ? Some(row) : None, row))))
            .Map(static chunks => chunks.Flatten());
    }

    private static IO<Seq<(Option<T> Old, T New)>> Updated<T>(DataConnection db, string insert, DataParameter[] cells) where T : class
        => ReadRows<T, (long Place, bool Fresh, T Row)>(
                db,
                $"WITH written AS ({insert} RETURNING WITH (OLD AS o, NEW AS n) o AS was, n AS now),"
                + " numbered AS (SELECT row_number() OVER () AS place, written.* FROM written)"
                + " SELECT place AS _place, half.fresh AS _fresh, (half.side).*"
                + " FROM numbered CROSS JOIN LATERAL (VALUES (false, was), (true, now)) AS half(fresh, side)"
                + " WHERE half.fresh OR was IS DISTINCT FROM NULL",
                cells,
                static (open, row) => (open.GetFieldValue<long>(0), open.GetFieldValue<bool>(1), row))
            .Map(static halves => toSeq(halves.AsEnumerable().GroupBy(static half => half.Place)
                .Select(static pair => (
                    Old: toSeq(pair).Find(static half => !half.Fresh).Map(static half => half.Row),
                    New: pair.Single(static half => half.Fresh).Row))).Strict());

    private static IO<Seq<TOut>> ReadRows<TRow, TOut>(DataConnection db, string sql, DataParameter[] cells, Func<DbDataReader, TRow, TOut> read) where TRow : class
        => IO.liftAsync(env => db.ExecuteReaderAsync(sql, env.Token, cells)).Using(reader =>
            from open in IO.lift(Optional(reader.Reader).ToFin(Fault.Of(StorageReason.Invalid, typeof(TRow))))
            from rows in IO.liftVAsync(env => reader.QueryToAsyncEnumerable<TRow>().Select(row => read(open, row)).ToArrayAsync(env.Token))
            select toSeq(rows).Strict());
}
