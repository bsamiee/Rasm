using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.PostgreSQL;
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
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextTag(string Value) {
    internal const string Suffix = "text_tag";
    internal const char Separator = '\u001F';

    internal Option<(string Kind, string Value)> Pair => Value.Split(Separator, 2) is [var kind, var value] ? Some((kind, value)) : None;

    internal static TextTag Of((string Kind, string Value) tag) => new($"{tag.Kind}{Separator}{tag.Value}");
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresInterpreter(IO<Instant> now, PostgresSources sources, Option<(DataConnection Db, Scope Scope)> ambient) : SqlInterpreter(now, sources, ambient) {

    // --- [SESSIONS]

    internal PostgresSources Sources { get; } = sources;

    protected override MappingSchema Mapping => Sources.Mapping;

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new PostgresInterpreter(now, Sources, Some((db, scope)));

    protected override IQueryable<TRow> Unlocked<TRow>(IQueryable<TRow> rows) => rows.AsPostgreSQL().ForUpdateSkipLockedHint();

    protected override string Kept(string column) => "DO SELECT";

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body)
        => (from connection in useAsync(IO.liftVAsync(env => Sources[Routed(access, isolation)].OpenConnectionAsync(env.Token)))
            from db in useAsync(IO.lift(() => new DataConnection(Sources.Options.UseConnection(PostgresSources.Provider, connection, disposeConnection: false))))
            let written = Sources.Written.Value
            from caught in when(
                Routed(access, isolation) is SqlAccess.Read && Sources.Replicated && written > default(NpgsqlLogSequenceNumber),
                Reached(db, written, Sources.Address.Limits.Statement, ["success", "not in recovery"]))
            from value in isolation.Match(
                Some: level => Transacted(connection, level, access is SqlAccess.Read ? NpgsqlTransactionOptions.ReadOnly | NpgsqlTransactionOptions.Deferrable : NpgsqlTransactionOptions.None, body),
                None: () => body(db))
            from noted in when(access is SqlAccess.Write, Noted(db))
            select value).Bracket();

    private static SqlAccess Routed(SqlAccess access, Option<IsolationLevel> isolation)
        => (access, isolation.Exists(static level => level is IsolationLevel.Serializable)) is (SqlAccess.Read, true) ? SqlAccess.Write : access;

    private IO<T> Transacted<T>(NpgsqlConnection connection, IsolationLevel isolation, NpgsqlTransactionOptions options, Func<DataConnection, IO<T>> body)
        => (from transaction in useAsync(IO.liftVAsync(env => connection.BeginTransactionAsync(isolation, options, env.Token)))
            from db in useAsync(IO.lift(() => new DataConnection(Sources.Options.UseTransaction(PostgresSources.Provider, transaction))))
            from value in body(db)
            from committed in IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit())
            select value).Bracket();

    internal Fin<IO<IO<T>>> Evented<T>(SqlAccess access, Func<DataConnection, IDocumentSession, IO<T>> run, Option<Scope> scope = default)
        => Session(
            access,
            (db, _) => (
                from transaction in IO.lift(Optional(db.Transaction as NpgsqlTransaction).ToFin(Fault.Of(DataReason.Unsupported, (Engine: typeof(IDocumentStore), Access: access))))
                from session in useAsync(IO.lift(() => Sources.Events.LightweightSession(SessionOptions.ForTransaction(transaction))))
                from value in run(db, session)
                select value).Bracket(),
            Some(IsolationLevel.ReadCommitted),
            scope);

    internal Fin<IO<IO<T>>> Locked<T>(Func<DataConnection, Instant, IO<T>> run, Option<Scope> scope = default)
        => Session(
            SqlAccess.Direct,
            (db, at) =>
                from backend in IO.liftAsync(env => db.ExecuteAsync<int>("SELECT pg_backend_pid()", env.Token))
                let connection = (NpgsqlConnection)db.OpenDbConnection()
                from direct in guard<Error>(backend == connection.ProcessID, static () => Fault.Of(DataReason.Unsupported, "pooler in place of a server session on the direct connection"))
                from bounded in IO.liftAsync(env => db.ExecuteAsync(
                    $"SET lock_timeout = '{Milliseconds(Sources.Address.Limits.Lock)}'; SET statement_timeout = 0; SET transaction_timeout = 0",
                    env.Token))
                let key = unchecked((int)(uint)(ContentKeys.Of("schema", hash => hash.Text(Sources.Address.DatabaseSchema)) & uint.MaxValue))
                from locked in IO.liftAsync(env => connection.GetGlobalLock(key, env.Token).ToUnit())
                from value in run(db, at).Ensuring(IO.liftAsync(() => connection.ReleaseGlobalLock(key, CancellationToken.None).ToUnit()))
                select value,
            scope: scope);

    // --- [POSITIONS]

    internal static IO<NpgsqlLogSequenceNumber> Position(DataConnection db)
        => IO.liftAsync(env => db.ExecuteAsync<NpgsqlLogSequenceNumber>("SELECT pg_current_wal_insert_lsn()", env.Token));

    internal IO<Unit> Noted(DataConnection db)
        => when(Sources.Replicated, Position(db).Bind(lsn => Sources.Written.SwapIO(held => held > lsn ? held : lsn)).Map(static _ => unit)).As();

    internal static IO<Unit> Reached(DataConnection db, NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, Seq<string> accepted)
        => from status in IO.liftAsync(env => db.ExecuteAsync<string>($"WAIT FOR LSN '{lsn}' WITH (TIMEOUT '{Milliseconds(timeout)}', NO_THROW)", env.Token))
           from reached in guard<Error>(accepted.Exists(held => string.Equals(held, status, StringComparison.Ordinal)), () => Fault.Of(DataReason.Unavailable, (Lsn: lsn, Status: status)))
           select reached;

    internal static string Milliseconds(NodaTime.Duration span) => string.Create(CultureInfo.InvariantCulture, $"{(long)span.TotalMilliseconds}ms");

    // --- [SCHEMA]

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => PostgresSchema.Reconcile(Sources, mode).Bind(reconcile => Locked((db, at) => reconcile((NpgsqlConnection)db.OpenDbConnection(), at)));

    protected override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => PostgresSchema.Upkeep(Sources, retention)
            .Bind(upkeep => Locked((db, at) =>
                from cleared in Cleared<NpgsqlTid>(db, at, RowId, mode, retention)
                from done in upkeep(at).Chores.MapM(chore => Worked(db, mode, chore.Step, chore.Found))
                from found in upkeep(at).Checks.MapM(check => Checked(db, check.Observers, check.Found))
                select cleared + done.Flatten() + found.Flatten()))
            .Map(static stage => stage | @catch(
                DataReason.Unsupported.IsCauseOf,
                static error => IO.pure(IO.pure(Seq<MaintenanceStep>(new MaintenanceStep.Finding(nameof(PostgresConnections.Direct), error.Message))))));

    private static IO<Seq<TRow>> Found<TRow>(DataConnection db, Seq<string> queries)
        => queries.IsEmpty
            ? IO.pure(Seq<TRow>())
            : IO.liftAsync(env => db.QueryToArrayAsync<TRow>(
                    $"SELECT * FROM ({string.Join(" UNION ALL ", queries)}) AS found({string.Join(", ", typeof(TRow).GetProperties().Select(static column => PostgresSources.Quote(column.Name)))})",
                    env.Token))
                .Map(static rows => toSeq(rows));

    private static IO<Seq<MaintenanceStep>> Worked(DataConnection db, MaintenanceMode mode, Func<Chore, MaintenanceStep> step, Seq<string> queries)
        => Found<Chore>(db, queries).Bind(rows => rows.MapM(row => mode switch {
            MaintenanceMode.Inspect => IO.pure(step(row)),
            MaintenanceMode.Apply => IO.liftAsync(env => db.ExecuteAsync(row.Statement, env.Token)).Map(_ => step(row)) | @catch(
                static error => error.HasException<PostgresException>(),
                error => IO.pure<MaintenanceStep>(new MaintenanceStep.Finding(row.Subject, error.Message, row.Statement))),
        }));

    private IO<Seq<MaintenanceStep>> Checked(DataConnection direct, Seq<SqlAccess> observers, Seq<string> queries)
        => observers
            .MapM(access => access is SqlAccess.Direct ? Found<Finding>(direct, queries) : Opened(access, None, db => Found<Finding>(db, queries)))
            .Map(static seen => seen.Tail
                .Fold(seen[0], static (held, other) => held.Filter(row => other.Exists(same => string.Equals(same.Subject, row.Subject, StringComparison.Ordinal))))
                .Map<MaintenanceStep>(static row => new MaintenanceStep.Finding(row.Subject, row.Reason, Optional(row.Remedy))));

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags)
        => (Fault.Unless(!events.IsEmpty, DataReason.Invalid, (Stream: stream, Events: typeof(TEvent))),
                Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains(TextTag.Separator, StringComparison.Ordinal)), DataReason.Invalid, (Stream: stream, Tags: tags)),
                Sources.Address.Identified(stream))
            .Apply(static (_, _, _) => unit)
            .As()
            .Bind(_ => Evented(SqlAccess.Write, (_, session) =>
                from built in IO.lift(() => Built(session, events, tags))
                from appended in Appended(session, stream, built, when)
                from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
                select Receipt(built[^1])));

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => (stream.Traverse(Sources.Address.Identified).As(),
                Fault.Unless(
                    stream.IsSome || (Sources.Address.Daemon.Exists(static mode => mode is not DaemonMode.Disabled) && !Sources.Address.AsyncProjections.IsEmpty),
                    DataReason.Unsupported,
                    (Log: typeof(TEvent), Sources.Address.Daemon)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Evented(SqlAccess.Read, (db, session) =>
                from mark in stream.IsSome
                    ? IO.pure(long.MaxValue)
                    : IO.liftAsync(env => db.ExecuteAsync<long>(
                        $"SELECT COALESCE(max(last_seq_id), 0) FROM {Logged("mt_event_progression")} WHERE name = '{ShardState.HighWaterMark}'",
                        env.Token))
                let ordered = tags
                    .Map(TextTag.Of)
                    .Fold(Selected<TEvent>(session, stream), static (rows, tag) => rows.Where(recorded => recorded.HasTag(tag)))
                    .Where(recorded => recorded.Sequence > fromSequence && recorded.Sequence <= mark)
                    .OrderBy(static recorded => recorded.Sequence)
                from found in IO.liftAsync(env => global::Marten.QueryableExtensions.ToListAsync(
                    limit.Fold(ordered.AsQueryable(), static (rows, count) => rows.Take(count)),
                    env.Token))
                from marked in IO.liftAsync(env => db.QueryToArrayAsync(
                    static row => (Sequence: row.GetInt64(0), Tag: new TextTag(row.GetString(1))),
                    $"SELECT seq_id, value FROM {Logged($"mt_event_tag_{TextTag.Suffix}")} WHERE seq_id = ANY(@sequences)",
                    env.Token,
                    new DataParameter("sequences", found.Select(static recorded => recorded.Sequence).ToArray())))
                let tagged = marked.ToLookup(static row => row.Sequence, static row => row.Tag.Pair)
                select toSeq(found).Choose(recorded => Recorded<TEvent>(recorded, toSeq(tagged[recorded.Sequence]).Somes()))));

    internal static IEvent[] Built<TEvent>(IDocumentSession session, Seq<TEvent> stated, Seq<(string Kind, string Value)> tags) where TEvent : class
        => [.. stated.Map(data => tags.Map(TextTag.Of).Fold(session.Events.BuildEvent(data), static (built, tag) => fun(() => built.AddTag(tag))().Return(() => built)))];

    internal static StreamReceipt Receipt(IEvent last) => new(Streamed(last), last.Version, last.Sequence);

    private static IO<StreamAction> Appended(IDocumentSession session, StreamKey stream, IEvent[] built, Option<Precondition> when)
        => when.Fold(
            IO.lift(() => stream.Switch(guid: id => session.Events.Append(id, built), @string: text => session.Events.Append(text, built))),
            (append, stated) => stated switch {
                Precondition.Absent => IO.lift(() => stream.Switch(guid: id => session.Events.StartStream(id, built), @string: text => session.Events.StartStream(text, built))),
                Precondition.Exists =>
                    from state in IO.liftAsync(env => stream.Switch(
                        guid: id => session.Events.FetchStreamStateAsync(id, env.Token),
                        @string: text => session.Events.FetchStreamStateAsync(text, env.Token)))
                    from present in guard<Error>(state is not null, () => Fault.Of(DataReason.NotFound, (Stream: stream, When: stated)))
                    from action in append
                    select action,
                Precondition.AtVersion { Version: var version } => IO.lift(() => stream.Switch(
                    guid: id => session.Events.Append(id, version + built.Length, built),
                    @string: text => session.Events.Append(text, version + built.Length, built))),
                Precondition.Matching => IO.fail<StreamAction>(Fault.Of(DataReason.Unsupported, (Stream: stream, When: stated))),
            });

    private IQueryable<IEvent> Selected<TEvent>(IDocumentSession session, Option<StreamKey> stream) where TEvent : class {
        Type[] types = [
            .. Sources.Events.Options.Events.AllKnownEventTypes().Select(static known => known.EventType)
                .Append(typeof(TEvent))
                .Where(static type => type is { IsAbstract: false, IsInterface: false } && type.IsAssignableTo(typeof(TEvent)))
                .Distinct(),
        ];
        IQueryable<IEvent> log = session.Events.QueryAllRawEvents();
        return stream.Match(
            Some: key => key.Switch(
                guid: id => log.Where(recorded => recorded.StreamId == id),
                @string: text => log.Where(recorded => recorded.StreamKey == text)),
            None: () => typeof(TEvent) == typeof(object) ? log : log.Where(recorded => recorded.EventTypesAre(types)));
    }

    private static Option<RecordedEvent<TEvent>> Recorded<TEvent>(IEvent recorded, Seq<(string Kind, string Value)> tags) where TEvent : class
        => recorded.Data is TEvent data
            ? new RecordedEvent<TEvent>(Streamed(recorded), recorded.Version, recorded.Sequence, Instant.FromDateTimeOffset(recorded.Timestamp), data, tags)
            : None;

    private static StreamKey Streamed(IEvent recorded) => recorded.StreamKey is { } text ? new StreamKey(text) : new StreamKey(recorded.StreamId);

    private string Logged(string table) => $"{PostgresSources.Quote(Sources.Address.DatabaseSchema)}.{table}";

    // --- [SEARCH]

    private const string RowId = "ctid";
    private static readonly MethodInfo s_probed = ((Func<IQueryable<object>, (string, string, string), DataParameter, int, IQueryable<Nearness>>)Probed<object, object>).Method
        .GetGenericMethodDefinition();

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => (Indexed<TRow>(), filter.Traverse(held => held.Predicate(Mapping)).As())
            .Apply(static (indexed, predicate) => (indexed.Lexical, indexed.Vectors, Predicate: predicate))
            .As()
            .Bind(search => Searched<TRow, NpgsqlTid>(
                mode,
                limit,
                RowId,
                search.Lexical.Map(static side => side.Column),
                (lexemes, depth) => Worded(search.Lexical, lexemes, search.Predicate, depth),
                (embedding, depth) => Nearest(search.Vectors, embedding, search.Predicate, depth)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from indexed in Indexed<TRow>()
           let entity = Mapping.GetEntityDescriptor(typeof(TRow))
           let names = indexed.Lexical.Map(static side => (Name: side.Index, Lists: Option<string>.None))
               + indexed.Vectors.Map(spec => (
                   Name: PostgresSources.Qualified(entity, spec.Name),
                   Lists: spec.Kind is VectorIndexKind.IvfFlat ? Some(PostgresSchema.Lists(Clause.Regclass(PostgresSources.Qualified(entity, entity.TableName)))) : None))
           from stated in Fault.Unless(!names.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Operation: nameof(RebuildIndex)))
           from plan in Locked((DataConnection db, Instant _) => names
               .MapM(index => Rebuilt(db, index.Name, index.Lists))
               .Map(static _ => unit))
           select plan;

    private static IO<int> Rebuilt(DataConnection db, string name, Option<string> lists)
        => from fitted in lists
               .Traverse(stated => IO.liftAsync(env => db.ExecuteAsync<long>($"SELECT {stated}", env.Token)))
               .As()
           from sized in fitted
               .Traverse(count => IO.liftAsync(env => db.ExecuteAsync(string.Create(CultureInfo.InvariantCulture, $"ALTER INDEX {name} SET (lists = {count})"), env.Token)))
               .As()
           from rebuilt in IO.liftAsync(env => db.ExecuteAsync($"REINDEX INDEX CONCURRENTLY {name}", env.Token))
           select rebuilt;

    private Fin<(Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> Lexical, Seq<SchemaSpec<TRow>.Vector> Vectors)> Indexed<TRow>() where TRow : class
        => from specs in Sources.Schema.Specs<TRow>().ToFin(Fault.Of(DataReason.Unsupported, typeof(TRow)))
           let entity = Mapping.GetEntityDescriptor(typeof(TRow))
           select (
               specs.Choose(static spec => spec is SchemaSpec<TRow>.Bm25 held ? Some(held) : None).Head.ToSeq().Bind(spec => spec.Columns.Choose(side => Optional(entity[side.Column.MemberName])
                   .Map(column => (column, side.Weight, PostgresSources.Qualified(entity, PostgresSchema.IndexName(spec.Name, column)), spec.Config)))),
               specs.Choose(static spec => spec is SchemaSpec<TRow>.Vector held ? Some(held) : None));

    private static Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Worded<TRow>(Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> sides,
        Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => Fault.Unless(!sides.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))
            .Map(_ => string.Join(' ', lexemes.Filter(static lexeme => !lexeme.IsExcluded).Map(static lexeme => lexeme.Text)))
            .Map(Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>> (text) => db =>
                from tuned in Tuned(db, ("default_text_search_config", sides[0].Config))
                let ranked = sides
                    .Map(side => lexemes
                        .Fold(Kept(db, predicate), (rows, lexeme) => lexeme switch {
                            { IsExcluded: true, Text: var excluded } => sides.Fold(
                                rows,
                                (clean, other) => clean.Where(row => SearchSql.Lacks(Sql.Property<string>(row, other.Column.MemberName), other.Config, excluded))),
                            { IsPhrase: true, Text: var phrase } => rows.Where(row => SearchSql.Holds(Sql.Property<string>(row, side.Column.MemberName), side.Config, phrase)),
                            _ => rows,
                        })
                        .OrderBy(row => SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index))
                        .Take(depth)
                        .Select(row => new {
                            Row = Sql.TableField<TRow, NpgsqlTid>(row, RowId),
                            Score = -side.Weight * SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index),
                        }))
                    .Aggregate(static (left, right) => left.Concat(right))
                    .GroupBy(static hit => hit.Row, static hit => hit.Score)
                    .Select(static scores => new { Row = scores.Key, Score = scores.Sum() })
                    .OrderByDescending(static hit => hit.Score)
                from found in IO.liftAsync(env => ranked.ToArrayAsync(env.Token))
                select toSeq(found).Map(static hit => (hit.Row, hit.Score)));

    private Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Nearest<TRow>(Seq<SchemaSpec<TRow>.Vector> specs, ReadOnlyMemory<float> embedding,
        Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from spec in specs
               .Find(static spec => spec.Quantization is not VectorQuantization.Int8)
               .ToFin(Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Vector))))
           from sized in Fault.Unless(spec.Dimensions == embedding.Length, DataReason.Invalid, (Row: typeof(TRow), spec.Dimensions, embedding.Length))
           from present in (!new Filter<TRow>.IsNull(spec.Column)).Predicate(Mapping)
           let entity = Mapping.GetEntityDescriptor(typeof(TRow))
           from column in entity.Described(spec.Column.MemberName)
           let query = new DataParameter { Value = new Vector(embedding), DataType = DataType.Udt, DbType = "vector" }
           let exact = $"({{0}} {PostgresSchema.Operators(spec.Metric).Exact} {{1}})"
           let masked = $"{PostgresSchema.Masked(spec, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : PostgresSchema.Operators(spec.Metric).Exact)} {PostgresSchema.Masked(spec, "{1}")}"
           select new Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>(db =>
               from tuned in Tuned(
                   db,
                   ("hnsw.ef_search", int.Clamp(depth, 40, 1000).ToString(CultureInfo.InvariantCulture)),
                   ("hnsw.iterative_scan", "relaxed_order"),
                   ("ivfflat.iterative_scan", "relaxed_order"))
               from probed in when(spec.Kind is VectorIndexKind.IvfFlat, IO.liftAsync(env => db.ExecuteAsync(
                   $"SELECT set_config('ivfflat.probes', {PostgresSchema.Probes(
                       Clause.Regclass(PostgresSources.Qualified(entity, spec.Name)),
                       Clause.Regclass(PostgresSources.Qualified(entity, entity.TableName)),
                       depth)}::text, true)",
                   env.Token)).Map(static _ => unit))
               from found in IO.liftAsync(env => s_probed
                   .MakeGenericMethod(typeof(TRow), column.MemberType)
                   .CreateDelegate<Func<IQueryable<TRow>, (string Member, string Masked, string Exact), DataParameter, int, IQueryable<Nearness>>>()(
                       Kept(db, predicate).Where(present),
                       (column.MemberName, masked, exact),
                       query,
                       depth)
                   .ToArrayAsync(env.Token))
               select toSeq(found).Map(hit => (hit.Row, SearchIndex.Similarity(spec.Metric, hit.Distance))));

    private static IQueryable<Nearness> Probed<TRow, TColumn>(IQueryable<TRow> rows, (string Member, string Masked, string Exact) sql, DataParameter query, int depth) where TRow : class where TColumn : notnull
        => rows
            .OrderBy(row => Sql.Expr<double>(sql.Masked, Sql.Property<TColumn>(row, sql.Member), query))
            .Take(depth)
            .Select(row => new Nearness { Row = Sql.TableField<TRow, NpgsqlTid>(row, RowId), Distance = Sql.Expr<double>(sql.Exact, Sql.Property<TColumn>(row, sql.Member), query) })
            .OrderBy(static hit => hit.Distance);

    private static IQueryable<TRow> Kept<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate) where TRow : class
        => predicate.Fold(db.GetTable<TRow>().TagQuery(nameof(QueryIndex)).AsQueryable(), static (rows, test) => rows.Where(test));

    private static IO<int> Tuned(DataConnection db, params Seq<(string Name, string Value)> settings)
        => IO.liftAsync(env => db.ExecuteAsync(
            "SELECT set_config(name, value, true) FROM unnest(@names, @settings) AS setting(name, value)",
            new {
                names = settings.Map(static setting => setting.Name).Add("plan_cache_mode").ToArray(),
                settings = settings.Map(static setting => setting.Value).Add("force_custom_plan").ToArray(),
            },
            env.Token));

    private sealed record Nearness {
        public NpgsqlTid Row { get; init; }

        public double Distance { get; init; }
    }

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => IO.pure(IO.pure(Sources.Notices.Heard(channel, prefix)));

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) {
        string slot = PostgresSources.Slot(Sources.Address, subscriber);
        IO<Unit> prepared = Opened(SqlAccess.Direct, None, db => IO.liftAsync(env => db.ExecuteAsync(
                "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = @slot AND invalidation_reason IS NOT NULL",
                new { slot },
                env.Token))
            .Bind(_ => IO.liftAsync(env => db.ExecuteAsync(
                """
                WITH started AS MATERIALIZED (
                    SELECT pg_create_logical_replication_slot(@slot, 'pgoutput', false, false, true) WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = @slot))
                SELECT pg_logical_emit_message(true, @slot, '') FROM started
                """,
                new { slot },
                env.Token).ToUnit())));
        return IO.pure(IO.pure(new Source<Option<ChangeNotice>>(SourceT
                .liftIO<IO, Atom<Option<PostgresFeed>>>(PostgresFeed.Held)
                .Bind(open => SourceT.foreverM(PostgresFeed
                    .Next(open, prepared, Sources.Replication(subscriber), PostgresSources.Channel(Sources.Address), slot, Now)
                    .MapFail(Faulted))))
            .Map(found => found.ToSeq().Bind(notice => channels
                .Filter(channel => notice.Channel.Length is 0 || string.Equals(channel, notice.Channel, StringComparison.Ordinal))
                .Map(channel => notice with { Channel = channel })))
            .Filter(static heard => !heard.IsEmpty)
            .Bind(static heard => heard.Map(Source.pure).Aggregate(static (first, second) => first + second))));
    }

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Session(SqlAccess.Write, (db, _) => IO
            .liftAsync(env => db.ExecuteAsync(
                "SELECT pg_notify(@channel, @payload), CASE WHEN current_setting('effective_wal_level') = 'logical' THEN pg_logical_emit_message(true, @channel, @payload) END",
                new { channel = PostgresSources.Channel(Sources.Address), payload = PostgresListener.Written(channel, message) },
                env.Token))
            .Map(static _ => Option<long>.None));

    // --- [FAULTS]

    private static readonly HashMap<string, DataReason> s_states = toHashMap(Seq<(DataReason Reason, Seq<string> States)>(
            (DataReason.Taken, [PostgresErrorCodes.UniqueViolation]),
            (DataReason.PreconditionFailed, [PostgresErrorCodes.NotNullViolation, PostgresErrorCodes.RestrictViolation, PostgresErrorCodes.ForeignKeyViolation,
                PostgresErrorCodes.CheckViolation, PostgresErrorCodes.ExclusionViolation]),
            (DataReason.Contended, [PostgresErrorCodes.SerializationFailure, PostgresErrorCodes.DeadlockDetected, PostgresErrorCodes.LockNotAvailable]),
            (DataReason.TimedOut, [PostgresErrorCodes.QueryCanceled, "25P03", "25P04"]),
            (DataReason.Unavailable, [PostgresErrorCodes.ReadOnlySqlTransaction]),
            (DataReason.SchemaBlocked, [PostgresErrorCodes.UndefinedTable, PostgresErrorCodes.UndefinedObject, PostgresErrorCodes.InvalidCatalogName]),
            (DataReason.AccessDenied, [PostgresErrorCodes.InsufficientPrivilege, PostgresErrorCodes.InvalidAuthorizationSpecification, PostgresErrorCodes.InvalidPassword]),
            (DataReason.Unsupported, [PostgresErrorCodes.FeatureNotSupported]))
        .Bind(static row => row.States.Map(state => (state, row.Reason))));

    protected override Option<(DataReason Reason, object Subject)> Classified(Exception thrown)
        => (thrown switch {
            PostgresException { SqlState: var state } when s_states.ContainsKey(state) => s_states.Find(state),
            NpgsqlException { IsTransient: true } => DataReason.Unavailable,
            PostgresException => DataReason.Invalid,
            ExistingStreamIdCollisionException => DataReason.Taken,
            EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => DataReason.Conflict,
            EventDeserializationFailureException or UnknownEventTypeException => DataReason.Unreadable,
            NonExistentStreamException => DataReason.NotFound,
            SchemaMigrationException => DataReason.SchemaBlocked,
            _ => Option<DataReason>.None,
        }).Map(reason => (reason, thrown is PostgresException server ? (object)(server.TableName, server.ConstraintName) : thrown.GetType()));
}

internal sealed class PostgresListener : IAsyncDisposable {
    private readonly CancellationTokenSource _stop = new();
    private readonly Action<ChangeNotice> _raise = static _ => { };
    private readonly LanguageExt.Event<ChangeNotice> _notices;
    private readonly IO<ChangeNotice> _missed;
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Unit> _listening;

    internal PostgresListener(NpgsqlDataSource direct, string channel, IO<Instant> now) {
        _notices = new LanguageExt.Event<ChangeNotice>(ref _raise);
        _missed = now.Map(static at => NoticePayload.Decoded("", "", at));
        _listening = new Microsoft.VisualStudio.Threading.AsyncLazy<Unit>(
            () => (from connection in useAsync(IO.liftVAsync(env => direct.OpenConnectionAsync(env.Token)))
                   from heard in IO.lift(() => connection.Notification += (_, notice) => _raise(Read(notice.Payload, now.Run())))
                   from command in useAsync(IO.lift(() => new NpgsqlCommand($"LISTEN {PostgresSources.Quote(channel)}", connection)))
                   from listened in IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token))
                   from missed in _missed.Bind(notice => IO.lift(() => _raise(notice)))
                   from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
                   select unit)
                .Bracket()
                .RetryWhile(Reconnecting, static error => !error.Is(Errors.Cancelled))
                .RunAsync(_stop.Token)
                .AsTask(),
            joinableTaskFactory: null);
    }

    public async ValueTask DisposeAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        await _listening.DisposeValueAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        _notices.Dispose();
        _stop.Dispose();
    }

    internal static Schedule Reconnecting { get; } = Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30));

    internal static string Written(string scope, string body) => $"{JsonSerializer.Serialize(scope)}\n{body}";

    internal Source<ChangeNotice> Heard(string channel, Option<string> prefix)
        => new Source<ChangeNotice>(SourceT
                .liftIO<IO, Source<ChangeNotice>>(
                    from notices in _notices.Subscribe()
                    from started in IO.lift(() => ignore(_listening.GetValueAsync(_stop.Token)))
                    from missed in _missed
                    select Source.pure(missed) + notices)
                .Bind(static notices => notices.runSource))
            .Filter(notice => (notice.Channel.Length is 0 || string.Equals(notice.Channel, channel, StringComparison.Ordinal)) && NoticePayload.Passes(notice, prefix))
            .Map(notice => notice with { Channel = channel });

    internal static ChangeNotice Read(string payload, Instant at)
        => payload.Split('\n', 2) is [var scope, var body] && JsonSerializer.Deserialize<string>(scope) is { } channel
            ? NoticePayload.Decoded(channel, body, at)
            : NoticePayload.Decoded("", "", at);
}

internal sealed class PostgresFeed : IAsyncDisposable {
    private readonly LogicalReplicationConnection _connection = new() { WalReceiverStatusInterval = TimeSpan.FromSeconds(1) };
    private readonly string _channel;
    private readonly string _slot;
    private readonly StoreTimeProvider _time;
    private readonly CancellationTokenSource _stop = new();
    private readonly Lazy<IAsyncEnumerator<PgOutputReplicationMessage>> _messages;
    private readonly Atom<Task<bool>> _arriving = Atom(Task.FromResult(result: true));
    private readonly Atom<Instant> _committed = Atom(Instant.MinValue);

    private PostgresFeed(string connection, string channel, string slot, IO<Instant> now) {
        (_connection.ConnectionString, _channel, _slot, _time) = (connection, channel, slot, new StoreTimeProvider(now));
        _messages = new Lazy<IAsyncEnumerator<PgOutputReplicationMessage>>(() => _connection
            .StartReplication(new PgOutputReplicationSlot(slot), new PgOutputReplicationOptions(channel, PgOutputProtocolVersion.V4, messages: true), _stop.Token)
            .GetAsyncEnumerator(_stop.Token));
    }

    internal static IO<Atom<Option<PostgresFeed>>> Held { get; } = use(static () => Atom(Option<PostgresFeed>.None), Closed);

    internal static IO<Option<ChangeNotice>> Next(Atom<Option<PostgresFeed>> open, IO<Unit> prepared, string connection, string channel, string slot, IO<Instant> now)
        => (from held in IO.lift(() => open.Value)
            from feed in held.Match(
                Some: IO.pure,
                None: () =>
                    from ready in prepared
                    from made in IO.lift(() => new PostgresFeed(connection, channel, slot, now))
                    from kept in open.SwapIO(_ => Some(made))
                    from started in IO.liftAsync(env => made._connection.Open(env.Token).ToUnit())
                    select made)
            from message in feed.Arrived
            from notice in feed.Read(message)
            select notice)
            .IfFail(error => Closed(open).Bind(_ => IO.fail<Option<ChangeNotice>>(error)))
            .RetryWhile(PostgresListener.Reconnecting, static error => error.Is(Errors.Closed) || error.Exception.Exists(static thrown => thrown
                is NpgsqlException { IsTransient: true } and not PostgresException { SqlState: PostgresErrorCodes.ConfigurationLimitExceeded or PostgresErrorCodes.ObjectNotInPrerequisiteState }));

    public async ValueTask DisposeAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        await ((Task)_arriving.Value).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        await _connection.DisposeAsync().ConfigureAwait(false);
        _stop.Dispose();
    }

    private static IO<Unit> Closed(Atom<Option<PostgresFeed>> open)
        => IO.lift(() => open.Value)
            .Bind(held => open.SwapIO(static _ => None).Bind(_ => held.Traverse(static feed => IO.liftVAsync(() => feed.DisposeAsync().ToUnit())).As()))
            .Map(static _ => unit);

    private IO<PgOutputReplicationMessage> Arrived
        => from arriving in _arriving.SwapIO(_ => _messages.Value.MoveNextAsync().AsTask())
           from waited in IO.lift(fun(() => _connection.SetReplicationStatus(_connection.LastReceivedLsn)))
               .Bind(_ => IO.liftAsync(env => arriving.WaitAsync(_connection.WalReceiverStatusInterval, _time, env.Token).ToUnit()).IfFail(static _ => IO.pure(unit)))
               .RepeatUntil(_ => arriving.IsCompleted)
           from arrived in IO.liftAsync(() => arriving)
               .MapFail(static error => error.HasException<NpgsqlException>() && !error.HasException<PostgresException>() ? Errors.Closed : error)
           from streaming in guard(arrived, Errors.Closed)
           select _messages.Value.Current;

    private IO<Option<ChangeNotice>> Read(PgOutputReplicationMessage message)
        => message switch {
            BeginMessage { TransactionCommitTimestamp: var at } => _committed.SwapIO(_ => Instant.FromDateTimeUtc(at)).Map(static _ => Option<ChangeNotice>.None),
            LogicalDecodingMessage { Prefix: var prefix, Data: var data } when string.Equals(prefix, _channel, StringComparison.Ordinal) || string.Equals(prefix, _slot, StringComparison.Ordinal) =>
                use(() => new StreamReader(data, leaveOpen: true))
                    .Bind(static reader => IO.liftAsync(env => reader.ReadToEndAsync(env.Token)))
                    .Bracket()
                    .Map(payload => Some(PostgresListener.Read(payload, _committed.Value))),
            CommitMessage { TransactionEndLsn: var end } => IO
                .lift(fun(() => _connection.SetReplicationStatus(end)))
                .Bind(_ => IO.liftAsync(env => _connection.SendStatusUpdate(env.Token).ToUnit()))
                .Map(static _ => Option<ChangeNotice>.None),
            _ => IO.pure(Option<ChangeNotice>.None),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class SearchSql {
    [Sql.Expression("({0} <@> to_bm25query({1}, {2}))", ServerSideOnly = true)]
    public static double Distance(string column, string text, string index) => throw new ServerSideOnlyException(nameof(Distance));

    [Sql.Expression("{0} @@ phraseto_tsquery({1}::regconfig, {2})", ServerSideOnly = true, IsPredicate = true, InlineParameters = true)]
    public static bool Holds(string column, string config, string phrase) => throw new ServerSideOnlyException(nameof(Holds));

    [Sql.Expression("({0} @@ phraseto_tsquery({1}::regconfig, {2})) IS NOT TRUE", ServerSideOnly = true, IsPredicate = true, InlineParameters = true)]
    public static bool Lacks(string column, string config, string phrase) => throw new ServerSideOnlyException(nameof(Lacks));
}
