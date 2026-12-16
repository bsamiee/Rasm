using System.Data;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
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
using NpgsqlTypes;
using Pgvector;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Data.Server.Postgres;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class SearchReader<TRow> : EntityReader<Option<Seq<SchemaSpec<TRow>>>> where TRow : class {
    public override Option<Seq<SchemaSpec<TRow>>> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) => specs is Seq<SchemaSpec<TRow>> held ? Some(held) : None;
}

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
                (query, depth) => Worded(search.Lexical, query, search.Predicate, depth),
                (embedding, depth) => Nearest(search.Vectors, embedding, search.Predicate, depth)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from indexed in Indexed<TRow>()
           let names = indexed.Lexical.Map(static side => side.Index) + indexed.Vectors.Map(spec => PostgresSources.Qualified(Mapping.GetEntityDescriptor(typeof(TRow)), spec.Name))
           from stated in Fault.Unless(!names.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Operation: nameof(RebuildIndex)))
           from plan in Locked((db, _) => names.MapM(name => IO.liftAsync(env => db.ExecuteAsync($"REINDEX INDEX CONCURRENTLY {name}", env.Token))).Map(static _ => unit))
           select plan;

    private Fin<(Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> Lexical, Seq<SchemaSpec<TRow>.Vector> Vectors)> Indexed<TRow>() where TRow : class
        => from specs in Sources.Schema.Entities(new SearchReader<TRow>()).Somes().Head.ToFin(Fault.Of(DataReason.Unsupported, typeof(TRow)))
           let entity = Mapping.GetEntityDescriptor(typeof(TRow))
           select (
               specs.Choose(static spec => spec is SchemaSpec<TRow>.Bm25 held ? Some(held) : None).Head.ToSeq().Bind(spec => spec.Columns.Choose(side => Optional(entity[side.Column.MemberName])
                   .Map(column => (column, side.Weight, PostgresSources.Qualified(entity, PostgresSchema.IndexName(spec.Name, column)), spec.Config)))),
               specs.Choose(static spec => spec is SchemaSpec<TRow>.Vector held ? Some(held) : None));

    private static Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Worded<TRow>(Seq<(ColumnDescriptor Column, double Weight, string Index, string Config)> sides,
        SearchQuery query, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => Fault.Unless(!sides.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))
            .Map(_ => string.Join(' ', query.Terms.Choose(Operand)))
            .Map(Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>> (text) => db =>
                from tuned in Tuned(db, ("default_text_search_config", sides[0].Config))
                let ranked = sides
                    .Map(side => query.Terms
                        .Fold(Kept(db, predicate), (rows, term) => term switch {
                            SearchTerm.Phrase { Text: var phrase } => rows.Where(row => SearchSql.Holds(Sql.Property<string>(row, side.Column.MemberName), side.Config, phrase)),
                            SearchTerm.Negated { Inner: var inner } => Operand(inner).Fold(rows, (kept, excluded) => sides.Fold(
                                kept,
                                (clean, other) => clean.Where(row => SearchSql.Lacks(Sql.Property<string>(row, other.Column.MemberName), other.Config, excluded)))),
                            SearchTerm.Word or SearchTerm.Field or SearchTerm.Flag => rows,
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

    private static Option<string> Operand(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var word } => Some(word),
            SearchTerm.Phrase { Text: var phrase } => Some(phrase),
            SearchTerm.Negated or SearchTerm.Field or SearchTerm.Flag => None,
        };

    private Fin<Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>> Nearest<TRow>(Seq<SchemaSpec<TRow>.Vector> specs, ReadOnlyMemory<float> embedding,
        Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from spec in specs
               .Find(static spec => spec.Quantization is not VectorQuantization.Int8)
               .ToFin(Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Vector))))
           from sized in Fault.Unless(spec.Dimensions == embedding.Length, DataReason.Invalid, (Row: typeof(TRow), spec.Dimensions, embedding.Length))
           from present in (!new Filter<TRow>.IsNull(spec.Column)).Predicate(Mapping)
           from held in PostgresSources.Columns(Mapping.GetEntityDescriptor(typeof(TRow)), [spec.Column])
           let column = held[0]
           let query = new DataParameter { Value = new Vector(embedding), DataType = DataType.Udt, DbType = "vector" }
           let exact = $"({{0}} {PostgresSchema.Operators(spec.Metric).Exact} {{1}})"
           let masked = $"{PostgresSchema.Masked(spec, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : PostgresSchema.Operators(spec.Metric).Exact)} {PostgresSchema.Masked(spec, "{1}")}"
           select new Func<DataConnection, IO<Seq<(NpgsqlTid Row, double Score)>>>(db =>
               from tuned in Tuned(
                   db,
                   ("hnsw.ef_search", int.Clamp(depth, 40, 1000).ToString(CultureInfo.InvariantCulture)),
                   ("hnsw.iterative_scan", "relaxed_order"),
                   ("ivfflat.iterative_scan", "relaxed_order"))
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

    protected override Error Faulted(Error error)
        => error.Is(Errors.TimedOut)
            ? Fault.Of(DataReason.Unavailable, typeof(PostgresAddress), inner: error)
            : error.Exception
                .Bind(Classified)
                .Map<Error>(found => Fault.Of(found.Reason, found.Thrown is PostgresException server ? (server.TableName, server.ConstraintName) : found.Thrown.GetType(), inner: error))
                .IfNone(error);

    private static Option<(Exception Thrown, DataReason Reason)> Classified(Exception thrown)
        => Reason(thrown).Map(reason => (Thrown: thrown, Reason: reason)) || Optional(thrown.InnerException).Bind(Classified);

    private static Option<DataReason> Reason(Exception thrown)
        => thrown switch {
            PostgresException { SqlState: var state } when s_states.ContainsKey(state) => s_states.Find(state),
            NpgsqlException { IsTransient: true } => DataReason.Unavailable,
            PostgresException => DataReason.Invalid,
            ExistingStreamIdCollisionException => DataReason.Taken,
            EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => DataReason.Conflict,
            EventDeserializationFailureException or UnknownEventTypeException => DataReason.Unreadable,
            NonExistentStreamException => DataReason.NotFound,
            SchemaMigrationException => DataReason.SchemaBlocked,
            LinqToDB.Common.LinqToDBConvertException => DataReason.Corrupt,
            LinqToDBException => DataReason.Invalid,
            _ => None,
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
