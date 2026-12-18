using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq.Expressions;
using System.Text.Json;
using JasperFx;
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
using Npgsql.Replication.PgOutput;
using Npgsql.Replication.PgOutput.Messages;
using NpgsqlTypes;
using Pgvector;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Core.Migrations;
using Weasel.Postgresql;
using Weasel.Postgresql.Tables;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TextTag(string Value) {
    internal const string Suffix = "text_tag";
    private const char Separator = '\u001F';

    internal Option<(string Kind, string Value)> Pair => Value.Split(Separator, 2) is [var kind, var value] ? Some((kind, value)) : None;

    internal static Fin<Seq<TextTag>> From(Seq<(string Kind, string Value)> tags)
        => Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains(Separator, StringComparison.Ordinal)), DataReason.Invalid, tags)
            .Map(_ => tags.Distinct().Map(static tag => new TextTag($"{tag.Kind}{Separator}{tag.Value}")).Strict());
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresInterpreter(IO<Instant> now, PostgresSources sources, Option<(DataConnection Db, Scope Scope)> ambient)
    : SqlInterpreter(now, sources.Dialect, sources, ambient) {

    // --- [SESSIONS]

    internal PostgresSources Sources { get; } = sources;

    protected override StoreCapabilities Capabilities
        => base.Capabilities | StoreCapabilities.Maintain | StoreCapabilities.Events | StoreCapabilities.Search
            | StoreCapabilities.Watch | StoreCapabilities.Follow | StoreCapabilities.Publish;

    protected override MappingSchema Mapping => Sources.Mapping;

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new PostgresInterpreter(now, Sources, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body) {
        SqlAccess route = (access, isolation.Exists(static level => level is IsolationLevel.Serializable)) is (SqlAccess.Read, true) ? SqlAccess.Write : access;
        NpgsqlTransactionOptions options = access is SqlAccess.Read
            ? isolation.Exists(static held => held is IsolationLevel.Serializable)
                ? NpgsqlTransactionOptions.ReadOnly | NpgsqlTransactionOptions.Deferrable
                : NpgsqlTransactionOptions.ReadOnly
            : NpgsqlTransactionOptions.None;
        return PostgresSources.Opened(Sources[route]).Using(
            connection => when(route is SqlAccess.Read && Sources.Replicated, Sources.Written.ValueIO.Bind(written => when(
                    written > default(NpgsqlLogSequenceNumber), Reached(connection, written, Sources.Address.Limits.Statement, WalPosition.StandbyReplay, primaryFallback: true))))
                .Bind(_ => isolation.Match(Some: level => Transacted(connection, level, options, body), None: () => Connected(connection).Using(body))),
            (connection, outcome) => when(access is SqlAccess.Write && outcome.IsSucc && Sources.Replicated, Connected(connection).Using(Noted))
                .As().Ensuring(IO.liftVAsync(() => connection.DisposeAsync().ToUnit())));
    }

    private IO<DataConnection> Connected(NpgsqlConnection connection)
        => IO.lift(() => new DataConnection(Sources.Options.UseConnection(PostgresSources.Provider, connection, disposeConnection: false)));

    private IO<T> Transacted<T>(NpgsqlConnection connection, IsolationLevel level, NpgsqlTransactionOptions options, Func<DataConnection, IO<T>> body)
        => IO.liftVAsync(env => connection.BeginTransactionAsync(level, options, env.Token)).Using(transaction =>
            from result in IO.lift(() => new DataConnection(Sources.Options.UseTransaction(PostgresSources.Provider, transaction))).Using(body)
            from committed in IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit())
            select result);

    internal Fin<IO<IO<T>>> Evented<T>(SqlAccess access, Func<DataConnection, IDocumentSession, IO<T>> run, Option<StreamKey> stream, Option<Scope> scope = default)
        => stream.Traverse(Sources.Address.Identified).As().Bind(_ => Session(
            access,
            (db, _) => IO.lift(Optional(db.Transaction as NpgsqlTransaction).ToFin(Fault.Of(DataReason.Unsupported, (Engine: typeof(IDocumentStore), Access: access))))
                .Map(transaction => Sources.Events.LightweightSession(SessionOptions.ForTransaction(transaction)))
                .Using(session => run(db, session)),
            Some(IsolationLevel.ReadCommitted),
            scope));

    internal Fin<IO<IO<T>>> Locked<T>(Func<DataConnection, Instant, IO<T>> run, Option<Scope> scope = default)
        => Session(
            SqlAccess.Direct,
            (db, at) => (
                from backend in Scalar<int>(db, "SELECT pg_backend_pid()")
                let connection = (NpgsqlConnection)db.OpenDbConnection()
                from direct in guard<Error>(backend == connection.ProcessID, () => Fault.Of(DataReason.Unsupported, (Backend: backend, Client: connection.ProcessID)))
                let key = unchecked((int)ContentKeys.Of("schema", hash => hash.Text(Sources.Address.DatabaseSchema)))
                from value in WithinMaintenanceLimits(db,
                    IO.liftAsync(env => connection.GetGlobalLock(key, env.Token).ToUnit()).Using(
                        _ => run(db, at).Bind(result => Noted(db).Map(_ => result)),
                        _ => IO.liftAsync(() => connection.ReleaseGlobalLock(key, CancellationToken.None).ToUnit())))
                select value),
            scope: scope);

    private IO<T> WithinMaintenanceLimits<T>(DataConnection db, IO<T> body)
        => Scalar<string>(db, """
            SELECT format('SET lock_timeout = %L; SET statement_timeout = %L; SET transaction_timeout = %L',
                current_setting('lock_timeout'), current_setting('statement_timeout'), current_setting('transaction_timeout'))
            """).Using(
            _ => Run(db, $"SET lock_timeout = '{Milliseconds(Sources.Address.Limits.Lock)}'; SET statement_timeout = 0; SET transaction_timeout = 0")
                .Bind(_ => body),
            restore => Run(db, restore).Map(unit).Uninterrupted);

    // --- [POSITIONS]

    internal static IO<int> Run(DataConnection db, string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token));

    internal static IO<T> Scalar<T>(DataConnection db, string sql) => IO.liftAsync(env => db.ExecuteAsync<T>(sql, env.Token));

    internal static IO<NpgsqlLogSequenceNumber> Position(DataConnection db) => Scalar<NpgsqlLogSequenceNumber>(db, "SELECT pg_current_wal_insert_lsn()");

    internal IO<Unit> Noted(DataConnection db)
        => when(Sources.Replicated,
            from lsn in Position(db)
            from advanced in Sources.Written.SwapIO(held => held > lsn ? held : lsn)
            select unit).As();

    internal Fin<IO<IO<Unit>>> WaitForPosition(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position, Option<Scope> scope)
        => Fault.Unless(scope.IsNone && AmbientScope.IsNone, DataReason.Unsupported, (Scope: scope, Operation: nameof(PostgresAddress.WaitForLsn)))
            .Map(_ => (position is WalPosition.PrimaryFlush ? Some(Sources.Direct) : Sources.Standby)
                .Traverse(source => PostgresSources.Opened(source).Using(connection => Reached(connection, lsn, timeout, position))).As()
                .Map(static _ => unit)
                .MapFail(Faulted)
                .Map(IO.pure));

    private static IO<Unit> Reached(NpgsqlConnection connection, NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position, bool primaryFallback = false) {
        string mode = position switch {
            WalPosition.StandbyReplay => "standby_replay",
            WalPosition.StandbyWrite => "standby_write",
            WalPosition.StandbyFlush => "standby_flush",
            WalPosition.PrimaryFlush => "primary_flush",
        };
        return from status in IO.lift(() => new NpgsqlCommand($"WAIT FOR LSN '{lsn}' WITH (MODE '{mode}', TIMEOUT '{Milliseconds(timeout)}', NO_THROW)", connection) {
            CommandTimeout = 0,
        }).Using(wait => IO.liftAsync(env => wait.ExecuteScalarAsync(env.Token)))
               from replayed in guard<Error>(
                   status is "success" || (primaryFallback && status is "not in recovery"),
                   () => Fault.Of(DataReason.Unavailable, (Lsn: lsn, Status: status)))
               select unit;
    }

    internal static string Milliseconds(NodaTime.Duration span) => string.Create(CultureInfo.InvariantCulture, $"{(long)span.TotalMilliseconds}ms");

    internal static IO<Seq<TRow>> QueryUnion<TRow>(DataConnection db, Seq<string> queries) {
        string columns = PostgresSources.Listed(toSeq(db.MappingSchema.GetEntityDescriptor(typeof(TRow)).Columns));
        string arms = string.Join(
            "\nUNION ALL\n",
            queries.Map((query, index) => string.Create(CultureInfo.InvariantCulture, $"SELECT {index} AS _ord, _q.* FROM ({query}) AS _q({columns})")));
        return queries.IsEmpty
            ? IO.pure(Seq<TRow>())
            : IO.liftAsync(env => db.QueryToArrayAsync<TRow>($"SELECT {columns} FROM ({arms}) AS _u ORDER BY _ord", env.Token)).Map(static rows => toSeq(rows));
    }

    // --- [SCHEMA]

    private static readonly PostgresqlMigrator s_migrator = new() { BuildIndexesConcurrentlyOnAlter = true };
    private static readonly DefaultMigrationLogger s_migrations = new(TextWriter.Null);

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => PostgresSchema.Read(Sources).Bind(schema => Locked((db, at) => {
            NpgsqlConnection connection = (NpgsqlConnection)db.OpenDbConnection();
            (ISchemaObject[] Objects, HashMap<Table, TablePlan> Plans) declared = schema.Declared();
            ILookup<CheckPhase, string> checks = schema.Checks(at, connection.Database, declared.Objects);

            IO<SchemaMigration> Determine(ISchemaObject[] objects) => IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, objects));

            IO<Seq<PlanRow>> Read(CheckPhase phase) => QueryUnion<PlanRow>(db, toSeq(checks[phase]));

            IO<Seq<SchemaStep>> ApplyPhase(CheckPhase phase)
                => from rows in Read(phase)
                   from allowed in IO.lift(StoreSchema.Gate(mode, rows.Bind(static row => row.ToSteps()).Strict()))
                   from executed in rows.Bind(static row => toSeq(row.Sql)).MapM(sql => Run(db, sql))
                   select allowed;

            IO<Seq<SchemaStep>> Apply(Seq<PlanRow> before, Seq<SchemaStep> changes, SchemaMigration dry, Seq<SchemaStep> steps)
                => from settled in before.IsEmpty
                       ? IO.pure((Migration: dry, Steps: steps))
                       : (from executed in before.Bind(static row => toSeq(row.Sql)).MapM(sql => Run(db, sql))
                          from migration in Determine(declared.Objects)
                          let compared = PostgresSchema.Compare(migration, declared.Plans, s_migrator)
                          from valid in IO.lift(Fault.Unless(compared.Repartitions.IsEmpty, DataReason.SchemaBlocked, compared.Repartitions))
                          from allowed in IO.lift(StoreSchema.Gate(mode, compared.Steps))
                          select (Migration: migration, Steps: allowed))
                   from applied in when(settled.Migration.Difference is not SchemaPatchDifference.None,
                       IO.liftAsync(env => s_migrator.ApplyAllAsync(connection, settled.Migration, AutoCreate.CreateOrUpdate, s_migrations, env.Token).ToUnit()))
                   from created in ApplyPhase(CheckPhase.Partition)
                   from analyzed in schema.Tables.Choose(static table => table.Analyze).MapM(sql => Run(db, sql))
                   from indexed in ApplyPhase(CheckPhase.Define)
                   from linked in ApplyPhase(CheckPhase.Reference)
                   from reloaded in Sources.Reloaded()
                   select changes + settled.Steps + created + indexed + linked;

            return from retired in Read(CheckPhase.Retire)
                   let live = retired.IsEmpty ? declared : schema.Declared(toSet(retired.Map(static row => row.Subject)))
                   from dry in Determine(live.Objects)
                   let comparison = PostgresSchema.Compare(dry, live.Plans, s_migrator)
                   let before = retired + comparison.Repartitions
                   let changes = before.Bind(static row => row.ToSteps()).Strict()
                   from tail in QueryUnion<PlanRow>(db, toSeq(checks[CheckPhase.Partition].Concat(checks[CheckPhase.Define]).Concat(checks[CheckPhase.Reference])))
                   from allowed in IO.lift(StoreSchema.Gate(mode, (changes + comparison.Steps + tail.Bind(static row => row.ToSteps())).Strict()))
                   from result in mode is SchemaMode.PlanOnly || allowed.IsEmpty ? IO.pure(allowed) : Apply(before, changes, dry, comparison.Steps)
                   select result;
        }));

    protected override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => from upkeep in PostgresMaintenance.Run(Sources, mode, retention, (access, read) => Opened(access, None, read))
           from plan in Locked((db, at) =>
               from cleared in Cleared<NpgsqlTid>(db, at, mode, retention)
               from changes in upkeep(db, at)
               select cleared + changes)
           select plan | @catch(
               DataReason.Unsupported.IsCauseOf,
               static error => IO.pure(IO.pure(Seq<MaintenanceStep>(new MaintenanceStep.Finding(nameof(PostgresConnections.Direct), error.Message)))));

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags) {
        Fin<IO<IO<StreamReceipt>>> Save(Func<IDocumentSession, IEvent[], IO<StreamAction>> append)
            => TextTag.From(tags).Bind(marked => Evented(SqlAccess.Write, (_, session) =>
                from built in IO.lift(() => Built(session, events, marked))
                from appended in append(session, built)
                from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
                select Receipt(built[^1]), stream));

        IO<StreamAction> Append(IDocumentSession session, IEvent[] built) => IO.lift(() => stream.Switch(id => session.Events.Append(id, built), key => session.Events.Append(key, built)));

        return when.Match(
            Some: stated => stated switch {
                Precondition.Absent => Save((session, built) => IO.lift(() =>
                    stream.Switch(id => session.Events.StartStream(id, built), key => session.Events.StartStream(key, built)))),
                Precondition.Exists => Save((session, built) =>
                    from state in IO.liftAsync(env => stream.Switch(
                        id => session.Events.FetchStreamStateAsync(id, env.Token),
                        key => session.Events.FetchStreamStateAsync(key, env.Token)))
                    from present in guard<Error>(state is not null, () => Fault.Of(DataReason.NotFound, (Stream: stream, When: stated)))
                    from added in Append(session, built)
                    select added),
                Precondition.AtVersion { Version: var version } =>
                    from valid in Fault.Unless(version >= 0 && version <= long.MaxValue - events.Count, DataReason.Invalid, (Stream: stream, When: stated))
                    let expected = version + events.Count
                    from plan in Save((session, built) => IO.lift(() =>
                        stream.Switch(id => session.Events.Append(id, expected, built), key => session.Events.Append(key, expected, built))))
                    select plan | @catch(DataReason.Taken.IsCauseOf, error =>
                        IO.fail<IO<StreamReceipt>>(Fault.Of(DataReason.Conflict, (Stream: stream, When: stated), inner: error))),
                Precondition.Matching => Fault.Of(DataReason.Unsupported, (Stream: stream, When: stated)),
            },
            None: () => Save(Append));
    }

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => from marked in TextTag.From(tags)
           from bounded in Fault.Unless(
               stream.IsSome || (Sources.Address.Coordinator.IsSome && !Sources.Address.AsyncProjections.IsEmpty),
               DataReason.Unsupported,
               (Log: typeof(TEvent), Sources.Address.Daemon))
           from plan in Evented(SqlAccess.Read, (db, session) => Recorded<TEvent>(db, session, stream, marked, fromSequence, limit), stream)
           select plan;

    private IO<Seq<RecordedEvent<TEvent>>> Recorded<TEvent>(DataConnection db, IDocumentSession session, Option<StreamKey> stream, Seq<TextTag> tags, long fromSequence,
        Option<int> limit) where TEvent : class
        => from mark in stream.IsSome
               ? IO.pure(long.MaxValue)
               : Scalar<long>(db, $"SELECT COALESCE(max(last_seq_id), 0) FROM {Logged("mt_event_progression")} WHERE name = '{ShardState.HighWaterMark}'")
           let ordered = tags
               .Fold(Selected<TEvent>(session, stream), static (rows, tag) => rows.Where(recorded => recorded.HasTag(tag)))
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

    internal static IEvent[] Built<TEvent>(IDocumentSession session, Seq<TEvent> stated, Seq<TextTag> tags) where TEvent : class
        => [.. stated.Map(data => {
            IEvent built = session.Events.BuildEvent(data);
            _ = tags.Iter(tag => built.AddTag(tag));
            return built;
        })];

    internal static StreamReceipt Receipt(IEvent last) => new(Streamed(last), last.Version, last.Sequence);

    private IQueryable<IEvent> Selected<TEvent>(IDocumentSession session, Option<StreamKey> stream) where TEvent : class {
        IQueryable<IEvent> log = stream.Fold(
            session.Events.QueryAllRawEvents(),
            static (IQueryable<IEvent> rows, StreamKey key) => key.Switch(
                id => rows.Where(recorded => recorded.StreamId == id),
                text => rows.Where(recorded => recorded.StreamKey == text)));
        if (typeof(TEvent) == typeof(object))
            return log;

        Type[] types = [
            .. Sources.Events.Options.Events.AllKnownEventTypes().Select(static known => known.EventType)
                .Append(typeof(TEvent))
                .Where(static type => type is { IsAbstract: false, IsInterface: false } && type.IsAssignableTo(typeof(TEvent)))
                .Distinct(),
        ];
        return log.Where(recorded => recorded.EventTypesAre(types));
    }

    private static StreamKey Streamed(IEvent recorded) => recorded.StreamKey is { } text ? new StreamKey(text) : new StreamKey(recorded.StreamId);

    private string Logged(string table) => $"{PostgresSources.Quote(Sources.Address.DatabaseSchema)}.{table}";

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => (Indexed<TRow>(), filter.Traverse(held => held.Predicate(Mapping)).As())
            .Apply(static (indexed, predicate) => (indexed.Entity, indexed.Lexical, indexed.Vectors, Predicate: predicate))
            .As()
            .Bind(search => Searched<TRow, NpgsqlTid>(
                mode, limit, Dialect.RowIdColumn, search.Lexical.Map(static side => side.Column),
                (rowId, lexemes, depth) => Worded(search.Lexical, rowId, lexemes, search.Predicate, depth),
                (rowId, embedding, depth) => Nearest(search.Entity, search.Vectors, rowId, embedding, search.Predicate, depth)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from indexed in Indexed<TRow>()
           let table = PostgresSources.Named(indexed.Entity).ToString()
           let indexes = indexed.Lexical.Map(static side => (Name: side.Index, Train: false))
               + indexed.Vectors.Map(spec => (Name: PostgresSources.Qualified(indexed.Entity, spec.Name), Train: spec.Kind is VectorIndexKind.IvfFlat))
           from stated in Fault.Unless(!indexes.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Operation: nameof(RebuildIndex)))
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
        => from specs in Sources.Schema.Specs<TRow>().ToFin(Fault.Of(DataReason.Unsupported, typeof(TRow)))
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
        => Fault.Unless(!sides.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))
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
                        .Select(row => new {
                            Row = rowId.Compile()(row),
                            Score = -side.Weight * SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index),
                        }))
                    .Aggregate(static (left, right) => left.Concat(right))
                    .GroupBy(static hit => hit.Row, static hit => hit.Score)
                    .Select(static scores => new { Row = scores.Key, Score = scores.Sum() })
                    .OrderByDescending(static hit => hit.Score)
                from found in IO.liftAsync(env => ranked.ToArrayAsync(env.Token))
                select toSeq(found).Map(static hit => (hit.Row, hit.Score)));

    private Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Nearest<TRow>(EntityDescriptor entity, Seq<SchemaSpec<TRow>.Vector> specs,
        Expression<Func<TRow, NpgsqlTid>> rowId, ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class {
        Seq<SchemaSpec<TRow>.Vector> available = specs.Filter(static spec => spec.Quantization is not VectorQuantization.Int8).Strict();
        return from supported in Fault.Unless(!available.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Vector)))
               from spec in available.Find(candidate => candidate.Dimensions == embedding.Length)
                   .ToFin(Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Dimensions: available.Map(static candidate => candidate.Dimensions), embedding.Length)))
               from present in (!Filter.IsNull(spec.Column)).Predicate(Mapping)
               let raw = spec.Column.Selector
               let vector = Expression.Lambda<Func<TRow, object>>(raw.Body, raw.Parameters)
               let query = new DataParameter { Value = new Vector(embedding), DataType = DataType.Udt, DbType = "vector" }
               let exactOp = PostgresSchema.Operators(spec.Metric).Exact
               let exact = $"({{0}} {exactOp} {{1}})"
               let masked = $"{PostgresSchema.Masked(spec, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : exactOp)} {PostgresSchema.Masked(spec, "{1}")}"
               let tuning = spec.Kind switch {
                   VectorIndexKind.Hnsw => Seq(("hnsw.ef_search", int.Clamp(depth, 40, 1000).ToString(CultureInfo.InvariantCulture)), ("hnsw.iterative_scan", "'relaxed_order'")),
                   VectorIndexKind.IvfFlat => Seq(
                       ("ivfflat.iterative_scan", "'relaxed_order'"),
                       ("ivfflat.probes", PostgresSchema.Probes(
                           SqlCheck.Regclass(PostgresSources.Qualified(entity, spec.Name)), SqlCheck.Regclass(PostgresSources.Named(entity).ToString()), depth))),
               }
               select new Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>(db =>
                   from tuned in Tuned(db, tuning)
                   from found in IO.liftAsync(env => Kept(db, predicate)
                       .Where(present)
                       .OrderBy(row => Sql.Expr<double>(masked, vector.Compile()(row), query))
                       .Take(depth)
                       .Select(row => new { Row = rowId.Compile()(row), Distance = Sql.Expr<double>(exact, vector.Compile()(row), query) })
                       .OrderBy(static hit => hit.Distance)
                       .ToArrayAsync(env.Token))
                   select toSeq(found).Map(hit => (hit.Row, SearchIndex.Similarity(spec.Metric, hit.Distance))));
    }

    private static IQueryable<TRow> Kept<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate) where TRow : class
        => predicate.Fold(db.GetTable<TRow>().TagQuery(nameof(QueryIndex)).AsQueryable(), static (rows, test) => rows.Where(test));

    private static IO<int> Tuned(DataConnection db, params Seq<(string Name, string Expression)> settings) {
        Seq<(string Name, string Expression)> all = settings.Add(("plan_cache_mode", "'force_custom_plan'"));
        string sets = string.Join(", ", all.Map(static setting => $"set_config({SqlCheck.Literal(setting.Name)}, ({setting.Expression})::text, true)"));
        return Run(db, $"SELECT {sets}");
    }

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => IO.pure(IO.pure(Sources.Notices.Heard(channel, prefix)));

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) {
        string publication = PostgresSources.Channel(Sources.Address);
        IO<string> prepared = Opened(SqlAccess.Direct, None, db =>
            from slot in Scalar<string>(db, $"SELECT {PostgresSources.Slot(Sources.Address, subscriber)}")
            from dropped in IO.liftAsync(env => db.ExecuteAsync(
                "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots"
                + " WHERE database = current_database() AND slot_name = @slot AND invalidation_reason IS NOT NULL",
                new { slot }, env.Token))
            from started in IO.liftAsync(env => db.ExecuteAsync(
                "WITH started AS MATERIALIZED (SELECT pg_create_logical_replication_slot(@slot, 'pgoutput', false, false, true)"
                + " WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = @slot))"
                + " SELECT pg_logical_emit_message(true, @slot, '') FROM started",
                new { slot }, env.Token))
            select slot);
        Seq<string> requested = channels.Distinct().Strict();
        Seq<ChangeNotice> Routed(Option<ChangeNotice> found)
            => found.ToSeq().Bind(notice => requested
                .Filter(channel => notice.Channel.Length is 0 || string.Equals(channel, notice.Channel, StringComparison.Ordinal))
                .Map(channel => notice with { Channel = channel }));

        return Sources.Address.Connections.Subscriber($"{Sources.Address.DatabaseSchema} {subscriber}")
            .Map(settings => IO.lift(() => new LogicalReplicationConnection(settings) { WalReceiverStatusInterval = TimeSpan.FromSeconds(1) })
                .Transferring(connection =>
                    from opened in IO.liftAsync(env => connection.Open(env.Token).ToUnit())
                    from supported in IO.lift(PostgresAddress.ValidateServerVersion(connection.PostgreSqlVersion))
                    from slot in prepared
                    from token in IO.token
                    select new PostgresFeed(connection, publication, slot, token)))
            .Map(connect => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
                .liftIO<IO, Ref<Option<PostgresFeed>>>(PostgresFeed.Held)
                .Bind(open => SourceT.foreverM(PostgresFeed.Next(open, connect).MapFail(Faulted).Map(Routed))
                    .Filter(static notices => !notices.IsEmpty)
                    .Bind(static notices => notices.FoldMap(Source.pure).runSource))))));
    }

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message) {
        string payload = $"{JsonSerializer.Serialize(channel)}\n{NoticePayload.Encoded(message, ChangeKind.Channel)}";
        return Session(SqlAccess.Write, (db, _) => IO
            .liftAsync(env => db.ExecuteAsync(
                "SELECT pg_notify(@channel, @payload), CASE WHEN current_setting('effective_wal_level') = 'logical'"
                + " THEN pg_logical_emit_message(true, @channel, @payload) END",
                new { channel = PostgresSources.Channel(Sources.Address), payload }, env.Token))
            .Map(static _ => Option<long>.None));
    }

    // --- [FAULTS]

    private static readonly HashMap<string, DataReason> s_states = toHashMap(Seq<(DataReason Reason, Seq<string> States)>(
            (DataReason.Taken, [PostgresErrorCodes.UniqueViolation]),
            (DataReason.PreconditionFailed, [PostgresErrorCodes.NotNullViolation, PostgresErrorCodes.RestrictViolation, PostgresErrorCodes.ForeignKeyViolation,
                PostgresErrorCodes.CheckViolation, PostgresErrorCodes.ExclusionViolation]),
            (DataReason.Contended, [PostgresErrorCodes.SerializationFailure, PostgresErrorCodes.DeadlockDetected, PostgresErrorCodes.LockNotAvailable]),
            (DataReason.TimedOut, [PostgresErrorCodes.QueryCanceled, PostgresErrorCodes.IdleSessionTimeout, "25P03", "25P04"]),
            (DataReason.Unavailable, [PostgresErrorCodes.ReadOnlySqlTransaction, PostgresErrorCodes.ConfigurationLimitExceeded]),
            (DataReason.SchemaBlocked, [PostgresErrorCodes.UndefinedTable, PostgresErrorCodes.UndefinedObject, PostgresErrorCodes.InvalidCatalogName]),
            (DataReason.AccessDenied, [PostgresErrorCodes.InsufficientPrivilege, PostgresErrorCodes.InvalidAuthorizationSpecification, PostgresErrorCodes.InvalidPassword]),
            (DataReason.Unsupported, [PostgresErrorCodes.FeatureNotSupported]))
        .Bind(static row => row.States.Map(state => (state, row.Reason))));

    internal static Error MapFault(Error error)
        => error.IsExpected
            ? error
            : error.Exception.Bind(Classified)
                .Map<Error>(found => Fault.Of(found.Reason, found.Subject, inner: error))
                .IfNone(error);

    private static Option<(DataReason Reason, object Subject)> Classified(Exception thrown)
        => (thrown switch {
            PostgresException { SqlState: var state, IsTransient: var transient } => s_states.Find(state) || (transient ? Some(DataReason.Unavailable) : Some(DataReason.Invalid)),
            NpgsqlException { IsTransient: true } => Some(DataReason.Unavailable),
            ExistingStreamIdCollisionException => Some(DataReason.Taken),
            EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => Some(DataReason.Conflict),
            EventDeserializationFailureException or UnknownEventTypeException => Some(DataReason.Unreadable),
            NonExistentStreamException => Some(DataReason.NotFound),
            SchemaMigrationException => Some(DataReason.SchemaBlocked),
            _ => Option<DataReason>.None,
        }).Map(reason => (Reason: reason, Subject: thrown is PostgresException server ? (object)(server.TableName, server.ConstraintName) : thrown.GetType()))
            || Optional(thrown.InnerException).Bind(Classified);
}

internal sealed class PostgresListener : IAsyncDisposable {
    private readonly CancellationTokenSource _stop = new();
    private readonly TaskCompletionSource _ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly IO<Instant> _now;
    private readonly Action<Fin<string>> _raise = static _ => { };
    private readonly LanguageExt.Event<Fin<string>> _notices;
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Unit> _listening;

    internal PostgresListener(NpgsqlDataSource direct, string channel, IO<Instant> now) {
        _now = now;
        _notices = new LanguageExt.Event<Fin<string>>(ref _raise);
        _listening = new Microsoft.VisualStudio.Threading.AsyncLazy<Unit>(
            () => PostgresSources.Opened(direct).Using(connection =>
                    from heard in IO.lift(() => connection.Notification += (_, notice) => _raise(notice.Payload))
                    from listened in IO.lift(() => new NpgsqlCommand($"LISTEN {PostgresSources.Quote(channel)}", connection))
                        .Using(command => IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token)))
                    from first in IO.lift(_ready.TrySetResult)
                    from missed in unless(first, IO.lift(() => _raise(""))).As()
                    from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
                    select unit)
                .RetryWhile(Reconnecting, static error => error.Is(Errors.TimedOut) || error.Exception.Exists(static thrown => thrown is NpgsqlException { IsTransient: true }))
                .IfFail(error => IO.lift(() => {
                    _ = _ready.TrySetException(error.ToException());
                    _raise(error);
                    return unit;
                }))
                .RunAsync(_stop.Token)
                .AsTask(),
            joinableTaskFactory: null);
    }

    public async ValueTask DisposeAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        _ = _ready.TrySetCanceled(_stop.Token);
        await _listening.DisposeValueAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        _notices.Dispose();
        _stop.Dispose();
    }

    internal static Schedule Reconnecting { get; } = Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30));

    internal Source<ChangeNotice> Heard(string channel, Option<string> prefix)
        => new Source<ChangeNotice>(SourceT
                .liftIO<IO, Source<Fin<string>>>(
                    from notices in _notices.Subscribe()
                    from started in IO.lift(() => ignore(_listening.GetValueAsync(_stop.Token)))
                    from ready in IO.liftAsync(env => _ready.Task.WaitAsync(env.Token).ToUnit())
                    select Source.pure<Fin<string>>("") + notices)
                .Bind(static notices => notices.runSource)
                .Bind(notice =>
                    from payload in IO.lift(notice)
                    from at in _now
                    select Read(payload, at)))
            .Filter(notice => (notice.Channel.Length is 0 || string.Equals(notice.Channel, channel, StringComparison.Ordinal)) && notice.Matches(prefix))
            .Map(notice => notice with { Channel = channel });

    internal static ChangeNotice Read(string payload, Instant at)
        => payload.Split('\n', 2) is [var scope, var body]
            ? Try.lift(() => Optional(JsonSerializer.Deserialize<string>(scope))).Run().ToOption().Flatten()
                .Map(channel => NoticePayload.Decoded(channel, body, at))
                .IfNone(() => NoticePayload.Decoded("", "", at))
            : NoticePayload.Decoded("", "", at);
}

file sealed class PostgresFeed(LogicalReplicationConnection connection, string channel, string slot, CancellationToken token) : IAsyncDisposable {
    private readonly LogicalReplicationConnection _connection = connection;
    private readonly IAsyncEnumerator<PgOutputReplicationMessage> _messages = connection
        .StartReplication(new PgOutputReplicationSlot(slot), new PgOutputReplicationOptions(channel, PgOutputProtocolVersion.V4, messages: true), token)
        .GetAsyncEnumerator(token);
    private readonly Atom<Instant> _committed = Atom(Instant.MinValue);

    internal static IO<Ref<Option<PostgresFeed>>> Held { get; } = use(static () => Ref(Option<PostgresFeed>.None), Closed);

    internal static IO<Option<ChangeNotice>> Next(Ref<Option<PostgresFeed>> open, IO<PostgresFeed> connect)
        => (from held in open.ValueIO
            from feed in held.Match(
                Some: IO.pure,
                None: () => connect.Transferring(created => atomicIO(() => open.Swap(_ => Some(created))).Map(_ => created)))
            from notice in feed.Read()
            select notice)
            .IfFail(error => Closed(open).Bind(_ => IO.fail<Option<ChangeNotice>>(error)))
            .RetryWhile(PostgresListener.Reconnecting, static error => error.Is(Errors.Closed) || error.Exception.Exists(static thrown => thrown is NpgsqlException {
                IsTransient: true,
            } and not PostgresException { SqlState: PostgresErrorCodes.ConfigurationLimitExceeded or PostgresErrorCodes.ObjectNotInPrerequisiteState }));

    private IO<Option<ChangeNotice>> Read()
        => from arrived in IO.liftVAsync(_messages.MoveNextAsync)
               .MapFail(static error => error.HasException<NpgsqlException>() && !error.HasException<PostgresException>() ? Errors.Closed : error)
           from streaming in guard(arrived, Errors.Closed)
           from notice in _messages.Current switch {
               BeginMessage { TransactionCommitTimestamp: var at } => _committed.SwapIO(_ => Instant.FromDateTimeUtc(at)).Map(static _ => Option<ChangeNotice>.None),
               LogicalDecodingMessage { Prefix: var prefix, Data: var data }
                   when string.Equals(prefix, channel, StringComparison.Ordinal) || string.Equals(prefix, slot, StringComparison.Ordinal) =>
                   (from reader in use(() => new StreamReader(data, leaveOpen: true))
                    from payload in IO.liftAsync(env => reader.ReadToEndAsync(env.Token))
                    select Some(PostgresListener.Read(payload, _committed.Value))).Bracket(),
               CommitMessage { TransactionEndLsn: var end } =>
                   from confirmed in IO.lift(() => _connection.SetReplicationStatus(end))
                   from sent in IO.liftAsync(env => _connection.SendStatusUpdate(env.Token).ToUnit())
                   select Option<ChangeNotice>.None,
               _ => IO.pure(Option<ChangeNotice>.None),
           }
           select notice;

    public ValueTask DisposeAsync() => new(IO.liftVAsync(() => _connection.DisposeAsync().ToUnit())
        .Ensuring(IO.liftVAsync(() => _messages.DisposeAsync().ToUnit())).RunAsync(CancellationToken.None).AsTask());

    private static IO<Unit> Closed(Ref<Option<PostgresFeed>> open)
        => (from held in atomicIO(() => (Held: open.Value, Detached: open.Swap(static _ => None)).Held)
            from closed in held.Traverse(static feed => IO.liftVAsync(() => feed.DisposeAsync().ToUnit())).As()
            select unit).Uninterrupted;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class SearchSql {
    [Sql.Expression("({0} <@> to_bm25query({1}, {2}))", ServerSideOnly = true)]
    public static double Distance(string column, string text, string index) => throw new ServerSideOnlyException(nameof(Distance));

    [Sql.Expression("(to_tsvector({1}::regconfig, {0}) @@ phraseto_tsquery({1}::regconfig, {2})) IS TRUE",
        ServerSideOnly = true, IsPredicate = true, InlineParameters = true)]
    public static bool Holds(string column, string config, string phrase) => throw new ServerSideOnlyException(nameof(Holds));
}
