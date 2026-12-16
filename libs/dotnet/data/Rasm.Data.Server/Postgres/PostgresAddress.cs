using System.Buffers;
using System.Collections.Generic;
using System.Data;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using JasperFx;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Mapping;
using Marten;
using Marten.Events;
using Marten.Events.Daemon.Coordination;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Pgvector;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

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
            from keys in conflictColumns.Traverse(column => postgres.Sources.Mapping.GetEntityDescriptor(typeof(T)).Described(column.MemberName)).As()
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

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class StoreTimeProvider(IO<Instant> now) : TimeProvider {
    public override DateTimeOffset GetUtcNow() => now.Run().ToDateTimeOffset();
}

internal sealed record PostgresSources(PostgresAddress Address, StoreSchema Schema, MappingSchema Mapping, NpgsqlDataSource Direct, NpgsqlDataSource Pooled, NpgsqlDataSource Read,
    IDocumentStore Events, Option<ProjectionCoordinator> Daemon, PostgresListener Notices, Seq<IAsyncDisposable> Owned) : IAsyncDisposable {
    private static readonly SearchValues<char> s_slot = SearchValues.Create("abcdefghijklmnopqrstuvwxyz0123456789_");

    internal static IDataProvider Provider { get; } = PostgreSQLTools.GetDataProvider(PostgreSQLVersion.v19);

    internal DataOptions Options { get; } = new DataOptions().UseMappingSchema(Mapping);

    internal Atom<NpgsqlLogSequenceNumber> Written { get; } = Atom(default(NpgsqlLogSequenceNumber));

    internal bool Replicated => !ReferenceEquals(Read, Pooled);

    internal NpgsqlDataSource this[SqlAccess access]
        => access switch {
            SqlAccess.Read => Read,
            SqlAccess.Write => Pooled,
            SqlAccess.Direct => Direct,
        };

    // --- [LIFECYCLE]

    internal static IO<PostgresSources> Open(PostgresAddress address, IO<Instant> now)
        => (from direct in Opened(address, SqlAccess.Direct, address.Connections.Direct)
            from pooled in address.Connections.Pooled.Traverse(source => Opened(address, SqlAccess.Write, source)).As()
            from read in address.Connections.Read.Traverse(source => Opened(address, SqlAccess.Read, source)).As()
            let writer = pooled.Map(static held => held.Source).IfNone(direct.Source)
            let schema = SqlInterpreter.Owned(address.Schema.IfNone(StoreSchema.Empty), database: address.DatabaseSchema)
            let mapping = new MappingSchema(schema.Mapping, Scalars(), Provider.MappingSchema)
            from events in useAsync(IO.lift(IDocumentStore () => DocumentStore.For(options => Configure(options, address, direct.Source, now))))
            from notices in useAsync(IO.lift(() => new PostgresListener(direct.Source, Channel(address), now)))
            from daemon in address.Daemon
                .Filter(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold)
                .Traverse(_ => useAsync(IO.lift(() => new ProjectionCoordinator(events, NullLogger<ProjectionCoordinator>.Instance)))
                    .Bind(static coordinator => IO.liftAsync(env => coordinator.StartAsync(env.Token).ToUnit()).Map(_ => coordinator)))
                .As()
            select new PostgresSources(
                address,
                schema,
                mapping,
                Targeted(direct.Source, TargetSessionAttributes.Primary),
                Targeted(writer, TargetSessionAttributes.Primary),
                read.Map(static held => held.Source).IfNone(() => Targeted(writer, TargetSessionAttributes.PreferStandby)),
                events,
                daemon,
                notices,
                direct.Owned + pooled.ToSeq().Bind(static held => held.Owned) + read.ToSeq().Bind(static held => held.Owned)
                    + Seq<IAsyncDisposable>(events, notices) + daemon.ToSeq().Map(IAsyncDisposable (held) => held)))
            .BracketFail();

    public ValueTask DisposeAsync()
        => new(Owned.Fold(IO.pure(unit), static (rest, owned) => IO.liftVAsync(() => owned.DisposeAsync().ToUnit()).Ensuring(rest)).RunAsync().AsTask());

    internal string Replication(string subscriber)
        => new NpgsqlConnectionStringBuilder(Address.Connections.Direct.Stated) { ApplicationName = $"{Address.DatabaseSchema} {subscriber}" } switch {
            { Host: var hosts } settings when hosts?.Contains(',', StringComparison.Ordinal) is true => $"{settings};Target Session Attributes=primary",
            var settings => settings.ToString(),
        };

    internal IO<Unit> Reloaded()
        => Seq(Direct, Pooled, Read).Distinct().MapM(static source => IO.liftAsync(env => source.ReloadTypesAsync(env.Token).ToUnit())).Map(static _ => unit);

    private static NpgsqlDataSource Targeted(NpgsqlDataSource source, TargetSessionAttributes session)
        => source is NpgsqlMultiHostDataSource hosts ? hosts.WithTargetSession(session) : source;

    private static IO<(NpgsqlDataSource Source, Seq<IAsyncDisposable> Owned)> Opened(PostgresAddress address, SqlAccess access, PostgresSource source)
        => source switch {
            NpgsqlDataSource held => IO.pure((Source: held, Owned: Seq<IAsyncDisposable>())),
            string connection => useAsync(IO.lift(() => {
                NpgsqlDataSourceBuilder builder = new($"Application Name={address.DatabaseSchema} {access};{access switch {
                    SqlAccess.Direct => "Keepalive=30;Max Auto Prepare=64",
                    SqlAccess.Write => "No Reset On Close=true",
                    SqlAccess.Read => "Max Auto Prepare=64;No Reset On Close=true",
                }};{connection}");
                _ = builder.UseNodaTime().UseVector();
                return address.JsonOptions.Fold(builder, static (held, options) => held.ConfigureJsonOptions(options)).Build();
            })).Map(static built => (Source: built, Owned: Seq<IAsyncDisposable>(built))),
        };

    private static void Configure(StoreOptions options, PostgresAddress address, NpgsqlDataSource direct, IO<Instant> now) {
        JsonSerializerOptions source = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions());
        options.Connection(direct);
        options.AutoCreateSchemaObjects = AutoCreate.None;
        options.DatabaseSchemaName = address.DatabaseSchema;
        options.UseSystemTextJsonForSerialization(
            new JsonSerializerOptions(source) { TypeInfoResolver = JsonTypeInfoResolver.Combine(source.TypeInfoResolver, new DefaultJsonTypeInfoResolver()) },
            EnumStorage.AsString);
        options.ConfigurePolly(static _ => { });
        options.ConfigureWritePolly(static _ => { });
        options.Events.StreamIdentity = address.StreamIdentity;
        options.Events.TimeProvider = new StoreTimeProvider(now);
        options.Events.UseListenNotifyForEventAppends = address.Daemon.Exists(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold);
        options.Events.AddEventTypes(address.EventTypes);
        _ = options.Events.RegisterTagType<TextTag, string>(static tag => tag.Value, TextTag.Suffix);
        _ = address.EventTagTypes.Iter(register => register(options.Events));
        _ = address.Projections.Iter(row => options.Projections.Add(row.Projection, row.Lifecycle));
        _ = address.Daemon.Iter(mode => options.Projections.AsyncMode = mode);
    }

    // --- [MAPPING]

    internal static string Quote(string name) => SchemaUtils.QuoteName(name, SchemaUtils.IdentifierUsage.General);

    internal static PostgresqlObjectName Named(EntityDescriptor entity) => new(entity.SchemaName ?? "public", entity.TableName, SchemaUtils.IdentifierUsage.General);

    internal static string Qualified(EntityDescriptor entity, string index) => $"{Quote(Named(entity).Schema)}.{Quote(index)}";

    internal static string Channel(PostgresAddress address) => Bounded($"{address.DatabaseSchema}.notices");

    internal static string Slot(PostgresAddress address, string subscriber)
        => $"{address.DatabaseSchema}_{(subscriber.AsSpan().ContainsAnyExcept(s_slot) ? Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(subscriber))) : subscriber)}";

    internal static string Bounded(string name) => Encoding.UTF8.GetByteCount(name) < 64 ? name : Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(name)));

    internal static string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(static column => Quote(column.ColumnName)));

    private static MappingSchema Scalars() {
        MappingSchema mapping = new();
        _ = Seq(
                new DbDataType(typeof(string), DataType.Text),
                new DbDataType(typeof(char), DataType.Text),
                new DbDataType(typeof(double), DataType.Double, "double precision"),
                new DbDataType(typeof(Instant), DataType.DateTimeOffset),
                new DbDataType(typeof(OffsetDateTime), DataType.DateTimeOffset),
                new DbDataType(typeof(LocalDateTime), DataType.DateTime2),
                new DbDataType(typeof(LocalDate), DataType.Date),
                new DbDataType(typeof(LocalTime), DataType.Time, "time without time zone"),
                new DbDataType(typeof(NodaTime.Duration), DataType.Interval),
                new DbDataType(typeof(Interval), DataType.Udt, "tstzrange"),
                new DbDataType(typeof(DateInterval), DataType.Udt, "daterange"),
                new DbDataType(typeof(NpgsqlTid), DataType.Udt, "tid"),
                new DbDataType(typeof(NpgsqlLogSequenceNumber), DataType.Udt, "pg_lsn"),
                new DbDataType(typeof(Vector), DataType.Udt, "vector"),
                new DbDataType(typeof(HalfVector), DataType.Udt, "halfvec"),
                new DbDataType(typeof(SparseVector), DataType.Udt, "sparsevec"),
                new DbDataType(typeof(ReadOnlyMemory<float>), DataType.Udt, "vector"))
            .Iter(type => mapping.AddScalarType(type.SystemType, new LinqToDB.SqlQuery.SqlDataType(type)));
        return mapping
            .SetConverter<Period, NodaTime.Duration>(static period => period.ToDuration())
            .SetConverter<Instant, OffsetDateTime>(static at => at.WithOffset(Offset.Zero))
            .SetConverter<ReadOnlyMemory<float>, DataParameter>(static embedding => new DataParameter(name: null, new Vector(embedding), DataType.Undefined))
            .SetConverter<Vector, ReadOnlyMemory<float>>(static embedding => embedding.Memory);
    }
}
