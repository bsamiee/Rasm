using System.Globalization;
using System.Linq.Expressions;
using System.Text;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using Marten;
using Marten.Events;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Data.Records;

namespace Rasm.Data.Server.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorScanMode {
    Off,
    StrictOrder,
    RelaxedOrder,
}

public enum RepackMode {
    Concurrent,
    Exclusive,
}

public enum ConflictAction {
    Update,
    Select,
}

[Flags]
internal enum LeafScopes {
    None = 0,
    Unscoped = 1,
    Read = 2,
    Write = 4,
}

// --- [MODELS] --------------------------------------------------------------------------

public union DecisionTarget(StreamKey, EventTagQuery);

public closed record PostgresEndpoint {
    public sealed record Connections(string Pooled, Option<string> Direct = default, Option<string> Read = default) : PostgresEndpoint;

    public sealed record DataSources(NpgsqlDataSource Pooled, Option<NpgsqlDataSource> Direct = default, Option<NpgsqlDataSource> Read = default) : PostgresEndpoint;
}

public sealed record PostgresAddress(PostgresEndpoint Endpoint) : StoreAddress {
    public Option<StoreSchema> Schema { get; init; }

    public string DatabaseSchema { get; init; } = "store";

    public StreamIdentity StreamIdentity { get; init; }

    public Seq<Type> EventTypes { get; init; }

    public Seq<Func<IEventStoreOptions, ITagTypeRegistration>> EventTagTypes { get; init; }

    public Seq<(IProjectionSource<IDocumentOperations, IQuerySession> Projection, ProjectionLifecycle Lifecycle)> Projections { get; init; }

    public Option<DaemonMode> Daemon { get; init; }

    public Option<JsonSerializerOptions> JsonOptions { get; init; }

    public static Op<Unit> VectorSearch(Option<int> efSearch = default, VectorScanMode iterativeScan = VectorScanMode.RelaxedOrder, Option<int> ivfProbes = default)
        => new VectorTune(efSearch, iterativeScan, ivfProbes);

    public static Op<NpgsqlLogSequenceNumber> CurrentLsn() => new LsnRead();

    public static Op<Unit> WaitForLsn(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout) => new LsnWait(lsn, timeout);

    public static Op<Unit> WaitForProjections(long highWaterSequence, NodaTime.Duration timeout) => new ProjectionWait(highWaterSequence, timeout);

    public static Op<Option<TState>> Aggregate<TState>(StreamKey stream, Option<long> atVersion = default) where TState : class => new StreamAggregate<TState>(stream, atVersion);

    public static Op<StreamReceipt> Decide<TState, TEvent>(DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide) where TState : class where TEvent : class
        => new StreamDecide<TState, TEvent>(target, decide);

    public static Op<Unit> RebuildProjection<TProjection>() where TProjection : IProjectionSource<IDocumentOperations, IQuerySession> => new ProjectionRebuild<TProjection>();

    public static Op<Unit> Repack<T>(RepackMode mode) where T : class => new TableRepack<T>(mode);

    public static Op<Seq<(Option<T> Old, T New)>> UpsertReturning<T>(Seq<T> rows, Seq<ColumnRef<T>> conflictColumns, ConflictAction onConflict) where T : class
        => new RowUpsert<T>(rows, conflictColumns, onConflict);

    public static Op<long> CopyJson<T>(Stream destination, Option<Filter<T>> where = default) where T : class => new RowCopy<T>(destination, where);

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => PostgresSources.Open(this, now).Map(StoreInterpreter (sources) => new PostgresInterpreter(now, sources, None));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal abstract record PostgresLeaf<T>(bool Idempotent, LeafScopes Scopes) : Op<T> {
    protected override bool IsIdempotent => Idempotent;

    protected abstract Fin<IO<IO<T>>> Planned(PostgresInterpreter postgres);

    protected override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => target is PostgresInterpreter postgres
            ? Fault
                .Unless(
                    (Scopes & scope
                        .Map(static held => held switch {
                            Scope.ReadTransaction => LeafScopes.Read,
                            Scope.WriteTransaction => LeafScopes.Write,
                            Scope.Batch => LeafScopes.None,
                        })
                        .IfNone(LeafScopes.Unscoped)) != LeafScopes.None,
                    DataReason.Unsupported,
                    (Leaf: GetType(), Scope: scope))
                .Bind(_ => Planned(postgres))
            : Fault.Of(DataReason.Unsupported, this);
}

internal sealed record LsnRead() : PostgresLeaf<NpgsqlLogSequenceNumber>(true, LeafScopes.Unscoped) {
    protected override Fin<IO<IO<NpgsqlLogSequenceNumber>>> Planned(PostgresInterpreter postgres)
        => postgres.Leased(PostgresRole.Pooled, static held => IO.liftAsync(env => held.Rows.ExecuteAsync<string>("SELECT pg_current_wal_insert_lsn()::text", env.Token))
            .Map(static text => NpgsqlLogSequenceNumber.Parse(text)));
}

internal sealed record LsnWait(NpgsqlLogSequenceNumber Lsn, NodaTime.Duration Timeout) : PostgresLeaf<Unit>(true, LeafScopes.Unscoped | LeafScopes.Read) {
    protected override Fin<IO<IO<Unit>>> Planned(PostgresInterpreter postgres)
        => postgres.Leased(PostgresRole.Read, held => IO.liftAsync(env => held.Rows.ExecuteAsync<string>(
                string.Create(CultureInfo.InvariantCulture, $"WAIT FOR LSN '{Lsn}' WITH (TIMEOUT '{(long)Timeout.TotalMilliseconds}ms', NO_THROW)"),
                env.Token))
            .Bind(status => status is "success" or "not in recovery" ? IO.pure(unit) : IO.fail<Unit>(Fault.Of(DataReason.Unavailable, (Lsn, Status: status)))));
}

internal sealed record TableRepack<T>(RepackMode Mode) : PostgresLeaf<Unit>(true, LeafScopes.Unscoped) where T : class {
    protected override Fin<IO<IO<Unit>>> Planned(PostgresInterpreter postgres)
        => postgres.Direct(connection => PostgresInterpreter.Executed(connection, Mode switch {
            RepackMode.Concurrent => $"REPACK (CONCURRENTLY) {postgres.Sources.Quoted<T>()}",
            RepackMode.Exclusive => $"REPACK {postgres.Sources.Quoted<T>()}",
        }).Map(static _ => unit));
}

internal sealed record RowCopy<T>(Stream Destination, Option<Filter<T>> Where) : PostgresLeaf<long>(true, LeafScopes.Unscoped | LeafScopes.Read) where T : class {
    protected override Fin<IO<IO<long>>> Planned(PostgresInterpreter postgres)
        => Where.Traverse(filter => filter.Predicate(postgres.Sources.Mapping)).As().Bind(predicate => postgres.Leased(PostgresRole.Read, held => use(IO.liftAsync(env =>
                held.Connection.BeginTextExportAsync(
                    $"COPY ({predicate.Fold(held.Rows.GetTable<T>().AsQueryable(), static (rows, filter) => rows.Where(filter)).InlineParameters().ToSqlQuery().Sql}) TO STDOUT (FORMAT json)",
                    env.Token)))
            .Bind(Copied)
            .Bracket()));

    private IO<long> Copied(TextReader reader)
        => +Monad.recur<IO, long, long>(0L, count => IO.liftVAsync(env => reader.ReadLineAsync(env.Token)).Bind(line => Optional(line).Match(
            Some: text => IO.liftVAsync(env => Destination.WriteAsync(Encoding.UTF8.GetBytes($"{text}\n"), env.Token).ToUnit()).Map(_ => Next.Loop<long, long>(count + 1)),
            None: () => IO.pure(Next.Done<long, long>(count)))));
}

internal sealed record RowUpsert<T>(Seq<T> Rows, Seq<ColumnRef<T>> ConflictColumns, ConflictAction OnConflict)
    : PostgresLeaf<Seq<(Option<T> Old, T New)>>(false, LeafScopes.Unscoped | LeafScopes.Write) where T : class {
    protected override Fin<IO<IO<Seq<(Option<T> Old, T New)>>>> Planned(PostgresInterpreter postgres)
        => from _ in Fault.Unless(!ConflictColumns.IsEmpty, DataReason.Invalid, (Row: typeof(T), ConflictColumns))
           let entity = postgres.Sources.Mapping.GetEntityDescriptor(typeof(T))
           from keys in ConflictColumns
               .Traverse(column => Optional(entity[column.MemberName]).ToFin(Fault.Of(DataReason.Invalid, (Row: typeof(T), Column: column.MemberName))))
               .As()
           from plan in postgres.Leased(PostgresRole.Pooled, held => Rows.IsEmpty ? IO.pure(Seq<(Option<T> Old, T New)>()) : Upserted(held, entity, keys))
           select plan;

    private IO<Seq<(Option<T> Old, T New)>> Upserted(PostgresLease held, EntityDescriptor entity, Seq<ColumnDescriptor> keys) {
        Seq<ColumnDescriptor> columns = toSeq(entity.Columns).Filter(static column => !column.SkipOnInsert);
        ParameterExpression stored = Expression.Parameter(typeof(T), nameof(stored));
        string statement = $"""
            INSERT INTO {PostgresSources.Qualified(entity)} ({string.Join(", ", columns.Map(static column => PostgresSources.Quote(column.ColumnName)))})
            VALUES {string.Join(", ", Rows.Map((_, row) => $"({string.Join(", ", columns.Map((_, cell) => string.Create(CultureInfo.InvariantCulture, $"@p{(row * columns.Count) + cell}")))})"))}
            ON CONFLICT ({string.Join(", ", keys.Map(static key => PostgresSources.Quote(key.ColumnName)))}) {OnConflict switch {
            ConflictAction.Update => $"DO UPDATE SET {string.Join(", ", columns
                .Filter(column => !keys.Exists(key => key.ColumnName == column.ColumnName))
                .Map(static column => $"{PostgresSources.Quote(column.ColumnName)} = EXCLUDED.{PostgresSources.Quote(column.ColumnName)}"))}",
            ConflictAction.Select => "DO SELECT",
        }}
            RETURNING WITH (OLD AS o) (o.{PostgresSources.Quote(keys[0].ColumnName)} IS NOT NULL) AS existed, *
            """;
        return from prior in OnConflict switch {
            ConflictAction.Update => IO.liftAsync(env => held.Rows.GetTable<T>()
                    .Where(Expression.Lambda<Func<T, bool>>(Rows.Map(row => Matched(keys, stored, Expression.Constant(row, typeof(T)))).Reduce(Expression.OrElse), stored))
                    .ToArrayAsync(env.Token))
                .Map(found => toHashMap(toSeq(found).Map(row => (Keyed(keys, row), row)))),
            ConflictAction.Select => IO.pure(HashMap<Seq<object?>, T>()),
        }
               from written in useAsync(IO.liftAsync(env => held.Rows.ExecuteReaderAsync(
                       statement,
                       env.Token,
                       [.. Rows.Bind(row => columns.Map(column => (Value: column.GetProviderValue(row), Type: column.GetDbDataType(true))))
                           .Map(static (cell, at) => new DataParameter(string.Create(CultureInfo.InvariantCulture, $"p{at}"), cell.Value, cell.Type))])))
                   .Bind(reader => IO.liftVAsync(env => reader.QueryToAsyncEnumerable<T>()
                       .Select(row => (Existed: reader.Reader is { } open && open.GetFieldValue<bool>(0), Row: row))
                       .ToArrayAsync(env.Token)))
                   .Bracket()
               let found = toHashMap(toSeq(written).Map(row => (Keyed(keys, row.Row), (Old: row.Existed ? prior.Find(Keyed(keys, row.Row)) || OnConflict switch {
                   ConflictAction.Select => Some(row.Row),
                   ConflictAction.Update => Option<T>.None,
               } : None, New: row.Row))))
               select Rows.Choose(row => found.Find(Keyed(keys, row)));
    }

    private static Seq<object?> Keyed(Seq<ColumnDescriptor> keys, T row) => keys.Map(key => key.GetProviderValue(row));

    private static Expression Matched(Seq<ColumnDescriptor> keys, Expression left, Expression right)
        => keys.Map(Expression (key) => Expression.Equal(Expression.PropertyOrField(left, key.MemberName), Expression.PropertyOrField(right, key.MemberName))).Reduce(Expression.AndAlso);
}
