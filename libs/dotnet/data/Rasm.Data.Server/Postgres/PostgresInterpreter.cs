using System.Data;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using Marten;
using Marten.Events;
using Marten.Exceptions;
using Marten.Services;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PostgresLease(NpgsqlConnection Connection, Option<NpgsqlTransaction> Transaction, DataConnection Rows, Instant At) {
    internal ITable<TRow> Table<TRow>([CallerMemberName] string operation = "") where TRow : class => Rows.GetTable<TRow>().TagQuery(operation);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresInterpreter(IO<Instant> now, PostgresSources sources, Option<(PostgresLease Lease, Scope Scope)> ambient) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    internal PostgresSources Sources { get; } = sources;

    protected override MappingSchema Mapping => Sources.Mapping;

    public override async ValueTask DisposeAsync() {
        await Sources.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [SCOPES]

    internal static Fin<Unit> Admitted(PostgresRole role, Option<Scope> scope)
        => Fault.Unless(
            role switch {
                PostgresRole.Direct => scope.IsNone,
                PostgresRole.Pooled => !scope.Exists(static held => held is Scope.ReadTransaction),
                PostgresRole.Read => true,
            },
            DataReason.Unsupported,
            (Role: role, Scope: scope));

    protected override Fin<Unit> Accepts(Scope scope) => Access(scope).Map(static _ => unit);

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(Access(scope)).Bind(access => Held(
            access.Role,
            Some(access.Isolation),
            held => IO.lift(() => plan(new PostgresInterpreter(Now, Sources, Some((held, scope))))).Flatten().Flatten()));

    private static Fin<(PostgresRole Role, IsolationLevel Isolation)> Access(Scope scope)
        => scope switch {
            Scope.ReadTransaction { Isolation: var isolation } => (PostgresRole.Read, isolation),
            Scope.WriteTransaction { Isolation: var isolation } => (PostgresRole.Pooled, isolation),
            Scope.Batch => Fault.Of(DataReason.Unsupported, (Engine: typeof(PostgresInterpreter), Scope: scope)),
        };

    internal Fin<IO<IO<T>>> Statement<T>(PostgresRole role, Func<PostgresLease, IO<T>> run) => Leased(role, None, run);

    internal Fin<IO<IO<T>>> Transacted<T>(PostgresRole role, Func<PostgresLease, IO<T>> run) => Leased(role, Some(IsolationLevel.ReadCommitted), run);

    internal Fin<IO<IO<T>>> Evented<T>(PostgresRole role, Func<PostgresLease, IDocumentSession, IO<T>> run)
        => Transacted(role, held => useAsync(IO.lift(() => Sources.Events.LightweightSession(held.Transaction.Match(
                Some: static open => SessionOptions.ForTransaction(open),
                None: () => SessionOptions.ForConnection(held.Connection)))))
            .Bind(session => run(held, session))
            .Bracket());

    internal Fin<IO<IO<T>>> Locked<T>(Func<PostgresLease, IO<T>> run)
        => Statement(PostgresRole.Direct, held =>
            from bounded in Executed(held.Connection, $"SET lock_timeout = '{Milliseconds(Sources.Address.Limits.Lock)}'; SET statement_timeout = 0; SET transaction_timeout = 0")
            let key = unchecked((int)(uint)(ContentKeys.Of("schema", hash => hash.Text(Sources.Address.DatabaseSchema)) & uint.MaxValue))
            from locked in IO.liftAsync(env => held.Connection.GetGlobalLock(key, env.Token).ToUnit())
            from value in run(held).Ensuring(IO.liftAsync(() => held.Connection.ReleaseGlobalLock(key).ToUnit()))
            select value);

    private Fin<IO<IO<T>>> Leased<T>(PostgresRole role, Option<IsolationLevel> isolation, Func<PostgresLease, IO<T>> run)
        => Admitted(role, ambient.Map(static held => held.Scope))
            .Map(_ => ambient.Match(Some: held => run(held.Lease).MapFail(Faulted), None: () => Held(role, isolation, run)).Staged());

    private IO<T> Held<T>(PostgresRole role, Option<IsolationLevel> isolation, Func<PostgresLease, IO<T>> run)
        => (from connection in useAsync(IO.liftVAsync(env => (role switch {
            PostgresRole.Direct => Sources.Direct,
            PostgresRole.Pooled => Sources.Pooled,
            PostgresRole.Read => Sources.Read,
        }).OpenConnectionAsync(env.Token)))
            from caught in when(
                role is PostgresRole.Read && Sources.Replicated && Sources.Written.Value > default(NpgsqlLogSequenceNumber),
                IO.lift(() => Sources.Written.Value).Bind(lsn => Reached(connection, lsn, Sources.Address.Limits.Statement, ["success", "not in recovery"])))
            from transaction in isolation
                .Traverse(level => useAsync(IO.liftVAsync(env => connection.BeginTransactionAsync(
                    level,
                    role is PostgresRole.Read ? NpgsqlTransactionOptions.ReadOnly : NpgsqlTransactionOptions.None,
                    env.Token))))
                .As()
            let options = new DataOptions().UseMappingSchema(Mapping)
            from rows in useAsync(IO.lift(() => new DataConnection(transaction.Match(
                Some: open => options.UseTransaction(PostgresSources.Provider, open),
                None: () => options.UseConnection(PostgresSources.Provider, connection, disposeConnection: false)))))
            from at in Now
            from value in run(new PostgresLease(connection, transaction, rows, at))
            from committed in transaction.Traverse(static open => IO.liftAsync(env => open.CommitAsync(env.Token).ToUnit())).As()
            from noted in when(role is PostgresRole.Pooled, Noted(connection))
            select value)
            .Bracket()
            .MapFail(Faulted);

    // --- [POSITIONS]

    internal static IO<NpgsqlLogSequenceNumber> Position(NpgsqlConnection connection) => Scalar<NpgsqlLogSequenceNumber>(connection, "SELECT pg_current_wal_insert_lsn()");

    internal IO<Unit> Noted(NpgsqlConnection connection)
        => when(Sources.Replicated, Position(connection).Bind(lsn => Sources.Written.SwapIO(held => held > lsn ? held : lsn)).Map(static _ => unit)).As();

    internal static IO<Unit> Reached(NpgsqlConnection connection, NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, Seq<string> accepted)
        => Scalar<string>(connection, $"WAIT FOR LSN '{lsn}' WITH (TIMEOUT '{Milliseconds(timeout)}', NO_THROW)")
            .Bind(status => accepted.Exists(held => held == status) ? IO.pure(unit) : IO.fail<Unit>(Fault.Of(DataReason.Unavailable, (Lsn: lsn, Status: status))));

    // --- [STATEMENTS]

    internal static string Milliseconds(NodaTime.Duration span) => string.Create(CultureInfo.InvariantCulture, $"{(long)span.TotalMilliseconds}ms");

    internal static IO<int> Executed(NpgsqlConnection connection, string statement)
        => useAsync(IO.lift(() => new NpgsqlCommand(statement, connection))).Bind(static command => IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token))).Bracket();

    internal static IO<T> Scalar<T>(NpgsqlConnection connection, string statement)
        => useAsync(IO.lift(() => new NpgsqlCommand(statement, connection))).Bind(static command => IO.liftAsync(env => command.ExecuteScalarAsync(env.Token))).Bracket()
            .Map(static value => (T)value!);

    // --- [CELLS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) => Got<Stored<EncodedBytes>>(collection, key, identity);

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put<Stored<EncodedBytes>, Revision>(collection, key, content, version, None, when, Stamped);

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Drop<Stored<EncodedBytes>>(collection, key, when);

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Statement(PostgresRole.Read, held => IO
            .liftAsync(env => Paged<Stored<EncodedBytes>>(held, collection, prefix, limit)
                .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, ByteCount = PostgresSql.ByteCount(row.Json, row.Bytes) })
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new Stored<Unit>(row.Key, unit, Stamped(row.Revision), row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)))));

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key) => Got<EncodedBytes>(keyspace, key, static stored => stored.Value);

    protected override Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Put<EncodedBytes, Unit>(keyspace, key, value, None, expiry, when, static _ => unit);

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Drop<EncodedBytes>(keyspace, key, when);

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Statement(PostgresRole.Read, held => IO
            .liftAsync(env => Paged<EncodedBytes>(held, keyspace, prefix, limit).Select(static row => row.Key).ToArrayAsync(env.Token))
            .Map(static keys => toSeq(keys)));

    private Fin<IO<IO<Option<T>>>> Got<T>(string scope, string key, Func<Stored<EncodedBytes>, T> read)
        => Statement(PostgresRole.Read, held => IO
            .liftAsync(env => Cells<T>(held, scope).Where(row => row.Key == key).ToArrayAsync(env.Token))
            .Map(found => toSeq(found).Head
                .Map(static row => (Row: row, Content: row.Json is { } json ? Encoding.UTF8.GetBytes(json) : row.Bytes ?? []))
                .Map(cell => read(new Stored<EncodedBytes>(
                    key,
                    new EncodedBytes(cell.Row.Codec, cell.Content),
                    Stamped(cell.Row.Revision),
                    cell.Row.UpdatedAt,
                    cell.Content.LongLength,
                    Optional(cell.Row.SchemaVersion))))));

    private Fin<IO<IO<T>>> Put<TCell, T>(string scope, string key, EncodedBytes content, Option<int> version, Option<NodaTime.Duration> expiry, Option<Precondition> when,
        Func<long, T> written)
        => Revised(when, (scope, key)).Bind(expected => Statement(PostgresRole.Pooled, held => {
            string? json = content.Kind == CodecKind.Json ? Encoding.UTF8.GetString(content.Bytes.Span) : null;
            CellRow<TCell> row = new(scope, key, 1, version.ToNullable(), content.Kind, json, json is null ? content.Bytes.ToArray() : null, held.At,
                expiry.Map(span => held.At + span).ToNullable());
            return (when.Exists(static stated => stated is not Precondition.Absent)
                    ? IO.liftVAsync(env => Cells<TCell>(held, scope, expected)
                        .Where(stored => stored.Key == key)
                        .Set(static stored => stored.Revision, static stored => stored.Revision + 1)
                        .Set(static stored => stored.SchemaVersion, row.SchemaVersion)
                        .Set(static stored => stored.Codec, row.Codec)
                        .Set(static stored => stored.Json, row.Json)
                        .Set(static stored => stored.Bytes, row.Bytes)
                        .Set(static stored => stored.UpdatedAt, row.UpdatedAt)
                        .Set(static stored => stored.ExpiresAt, row.ExpiresAt)
                        .UpdateWithOutputAsync(static (_, stored) => stored.Revision)
                        .ToArrayAsync(env.Token))
                    : Inserted<CellRow<TCell>, long>(
                        held,
                        row,
                        [nameof(row.Scope), nameof(row.Key)],
                        columns => $"{PostgresSources.Overwriting(columns.Filter(static column => column.MemberName is not nameof(row.Revision)))}, revision = stored.revision + 1"
                            + (when.IsSome ? " WHERE stored.expires_at <= EXCLUDED.updated_at" : ""),
                        "revision"))
                .Bind(revisions => Met<TCell, T>(held, toSeq(revisions).Head.Map(written), when, scope, key));
        }));

    private Fin<IO<IO<bool>>> Drop<TCell>(string scope, string key, Option<Precondition> when)
        => (Fault.Unless(!when.Exists(static held => held is Precondition.Absent), DataReason.Invalid, (Scope: scope, Key: key, When: when)), Revised(when, (scope, key)))
            .Apply(static (_, expected) => expected)
            .As()
            .Bind(expected => Statement(PostgresRole.Pooled, held => IO
                .liftAsync(env => Cells<TCell>(held, scope, expected).Where(row => row.Key == key).DeleteAsync(env.Token))
                .Bind(count => Met<TCell, bool>(held, Some(count > 0).Filter(dropped => dropped || when.IsNone), when, scope, key))));

    private static IO<T> Met<TCell, T>(PostgresLease held, Option<T> written, Option<Precondition> when, string scope, string key)
        => written.Match(
            Some: static value => IO.pure(value),
            None: () => when.Exists(static stated => stated is Precondition.Absent)
                ? IO.fail<T>(Fault.Of(DataReason.Taken, (Scope: scope, Key: key)))
                : IO.liftAsync(env => Cells<TCell>(held, scope).Where(row => row.Key == key).Select(static row => row.Revision).ToArrayAsync(env.Token))
                    .Bind(found => IO.fail<T>(Fault.Of(found is [] ? DataReason.NotFound : DataReason.Conflict, (Scope: scope, Key: key)))));

    private static Fin<Option<long>> Revised<TKey>(Option<Precondition> when, TKey key)
        => when
            .Traverse(held => held switch {
                Precondition.Matching { Revision: var revision } => parseLong(revision.To()).Map(Some).ToFin(Fault.Of(DataReason.Invalid, (Key: key, Revision: revision))),
                Precondition.AtVersion { Version: var stated } => Fin.Succ(Some(stated)),
                Precondition.Absent or Precondition.Exists => Fin.Succ(Option<long>.None),
            })
            .As()
            .Map(static held => held.Flatten());

    private static IQueryable<CellRow<TCell>> Cells<TCell>(PostgresLease held, string scope, Option<long> revision = default, [CallerMemberName] string operation = "")
        => revision.Fold(
            held.Table<CellRow<TCell>>(operation).Where(row => row.Scope == scope && (row.ExpiresAt == null || row.ExpiresAt > held.At)),
            static (rows, expected) => rows.Where(row => row.Revision == expected));

    private static IQueryable<CellRow<TCell>> Paged<TCell>(PostgresLease held, string scope, Option<string> prefix, Option<int> limit)
        => limit.Fold(
            prefix.Fold(Cells<TCell>(held, scope), static (rows, stated) => rows.Where(row => PostgresSql.Prefixed(row.Key, stated))).OrderBy(static row => row.Key).AsQueryable(),
            static (rows, count) => rows.Take(count));

    private static Revision Stamped(long revision) => Revision.Create(revision.ToString(CultureInfo.InvariantCulture));

    private IO<T[]> Inserted<TRow, T>(PostgresLease held, TRow row, Seq<string> keys, Func<Seq<ColumnDescriptor>, string> action, string output,
        [CallerMemberName] string operation = "") where TRow : class {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        (string sql, DataParameter[] cells) = PostgresSources.Upserts(entity, Seq(row), keys.Choose(key => Optional(entity[key])), action)[0];
        return IO.liftAsync(env => held.Rows.QueryToArrayAsync<T>($"/* {operation} */ {sql} RETURNING {output}", env.Token, cells));
    }

    // --- [ROWS]

    protected override Fin<IO<DataConnection>> Connection(Option<Scope> scope)
        => ambient.Match(
            Some: static held => IO.pure(held.Lease.Rows),
            None: () => IO.lift(() => new DataConnection(new DataOptions()
                .UseConnectionFactory(PostgresSources.Provider, _ => Sources.Pooled.CreateConnection())
                .UseMappingSchema(Mapping))));

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope)
        => SelectOn(Mapping, where, order, limit).Bind(body => Statement(PostgresRole.Read, held => body(held.Rows)));

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => mode switch {
            WriteMode.Upsert =>
                from entity in Fin.Succ(Mapping.GetEntityDescriptor(typeof(TRow)))
                let keys = PostgresSources.Keys(entity)
                from keyed in Fault.Unless(!keys.IsEmpty, DataReason.Invalid, (Row: typeof(TRow), Mode: mode))
                from plan in Transacted(PostgresRole.Pooled, held => PostgresSources.Upserts(entity, rows, keys, PostgresSources.Overwriting)
                    .MapM(statement => IO.liftAsync(env => held.Rows.ExecuteAsync(statement.Sql, env.Token, statement.Cells)))
                    .Map(static counts => counts.Sum(static count => (long)count)))
                select plan,
            WriteMode.Insert or WriteMode.BulkCopy or WriteMode.Update or WriteMode.Merge or WriteMode.Delete => WriteOn(mode, rows).Bind(body => Transacted(
                PostgresRole.Pooled,
                held => body(held.Rows))),
        };

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => UpdateOn(Mapping, where, updates).Bind(body => Statement(PostgresRole.Pooled, held => body(held.Rows)));

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => DeleteOn(Mapping, where).Bind(body => Statement(PostgresRole.Pooled, held => body(held.Rows)));

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => PostgresSchema.Reconcile(Sources, mode).Bind(Locked);

    // --- [EVENTS]

    internal static IEvent[] Built<TEvent>(IDocumentSession session, Seq<TEvent> stated, Seq<(string Kind, string Value)> tags) where TEvent : class
        => [.. stated.Map(data => tags.Map(TextTag.Of).Fold(session.Events.BuildEvent(data), static (built, tag) => fun(() => built.AddTag(tag))().Return(() => built)))];

    internal static StreamReceipt Receipt(IEvent last) => new(Streamed(last), last.Version, last.Sequence);

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags)
        => (Fault.Unless(!events.IsEmpty, DataReason.Invalid, (Stream: stream, Events: typeof(TEvent))),
                Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains(TextTag.Separator)), DataReason.Invalid, (Stream: stream, Tags: tags)),
                Sources.Address.Identified(stream))
            .Apply(static (_, _, _) => unit)
            .As()
            .Bind(_ => Evented(PostgresRole.Pooled, (_, session) =>
                from built in IO.lift(() => Built(session, events, tags))
                let append = IO.lift(() => stream.Switch(guid: id => session.Events.Append(id, built), @string: text => session.Events.Append(text, built)))
                from appended in when.Fold(append, (next, stated) => stated switch {
                    Precondition.Absent => IO.lift(() => stream.Switch(
                        guid: id => session.Events.StartStream(id, built),
                        @string: text => session.Events.StartStream(text, built))),
                    Precondition.Exists => IO
                        .liftAsync(env => stream.Switch(
                            guid: id => session.Events.FetchStreamStateAsync(id, env.Token),
                            @string: text => session.Events.FetchStreamStateAsync(text, env.Token)))
                        .Bind(state => state is null ? IO.fail<StreamAction>(Fault.Of(DataReason.NotFound, stream)) : next),
                    Precondition.AtVersion { Version: var version } => next.Map(action => fun(() => action.ExpectedVersionOnServer = version)().Return(() => action)),
                    Precondition.Matching => IO.fail<StreamAction>(Fault.Of(DataReason.Unsupported, (Stream: stream, When: stated))),
                })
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
            .Bind(_ => Evented(PostgresRole.Read, (held, session) =>
                from mark in stream.IsSome
                    ? IO.pure(long.MaxValue)
                    : Scalar<long>(held.Connection, $"SELECT COALESCE(max(last_seq_id), 0) FROM {Kept("mt_event_progression")} WHERE name = '{ShardState.HighWaterMark}'")
                let types = (Type[])[
                    .. Sources.Events.Options.Events.AllKnownEventTypes().Select(static known => known.EventType)
                        .Append(typeof(TEvent))
                        .Where(static type => type is { IsAbstract: false, IsInterface: false } && type.IsAssignableTo(typeof(TEvent)))
                        .Distinct(),
                ]
                let within = session.Events.QueryAllRawEvents().Where(recorded => recorded.Sequence > fromSequence && recorded.Sequence <= mark)
                let keyed = stream.Fold(
                    typeof(TEvent) == typeof(object) ? within : within.Where(recorded => recorded.EventTypesAre(types)),
                    static (rows, key) => key.Switch(
                        rows,
                        guid: static (log, id) => log.Where(recorded => recorded.StreamId == id),
                        @string: static (log, text) => log.Where(recorded => recorded.StreamKey == text)))
                let ordered = tags.Map(TextTag.Of).Fold(keyed, static (rows, tag) => rows.Where(recorded => recorded.HasTag(tag))).OrderBy(static recorded => recorded.Sequence)
                from found in IO.liftAsync(env => Marten.QueryableExtensions.ToListAsync(
                    limit.Fold(ordered.AsQueryable(), static (rows, count) => rows.Take(count)),
                    env.Token))
                from marked in IO.liftAsync(env => held.Rows.QueryToArrayAsync(
                    static row => (Sequence: row.GetInt64(0), Tag: new TextTag(row.GetString(1))),
                    $"SELECT seq_id, value FROM {Kept($"mt_event_tag_{TextTag.Suffix}")} WHERE seq_id = ANY(@sequences)",
                    env.Token,
                    new DataParameter("sequences", found.Select(static recorded => recorded.Sequence).ToArray())))
                let tagged = marked.ToLookup(static row => row.Sequence, static row => row.Tag.Pair)
                select toSeq(found).Choose(recorded => recorded.Data is TEvent data
                    ? Some(new RecordedEvent<TEvent>(
                        Streamed(recorded),
                        recorded.Version,
                        recorded.Sequence,
                        Instant.FromDateTimeOffset(recorded.Timestamp),
                        data,
                        toSeq(tagged[recorded.Sequence]).Somes()))
                    : None)));

    private static StreamKey Streamed(IEvent recorded) => recorded.StreamKey is { } text ? new StreamKey(text) : new StreamKey(recorded.StreamId);

    private string Kept(string table) => $"{PostgresSources.Quote(Sources.Address.DatabaseSchema)}.{table}";

    // --- [QUEUES]

    protected override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Statement(PostgresRole.Pooled, held =>
            from id in IO.lift(() => WorkId.From(Guid.CreateVersion7(held.At.ToDateTimeOffset())))
            from queued in Inserted<WorkRow, Guid>(
                held,
                new WorkRow(id, queue, partition, WorkStatus.Ready, priority, data.Bytes.ToArray(), data.Kind, maxAttempts,
                    held.At + delay.IfNone(NodaTime.Duration.Zero), dedupeKey.ValueUnsafe()),
                [nameof(WorkRow.Queue), nameof(WorkRow.Partition), nameof(WorkRow.DedupeKey)],
                static _ => $"WHERE {PostgresSchema.Deduplicated} DO SELECT",
                "id")
            from outcome in IO.lift(WorkId.From(queued[0]).Map(found => new WriteOutcome<WorkId>(found, Deduplicated: found != id)))
            select outcome);

    protected override Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Statement(PostgresRole.Pooled, held =>
            from token in IO.lift(Guid () => Guid.CreateVersion7(held.At.ToDateTimeOffset()))
            let due = partition.Fold(Work(held, queue).Where(row => row.VisibleAt <= held.At), static (rows, stated) => rows.Where(row => row.Partition == stated))
            from lapsed in IO.liftAsync(env => Reopened(Unlocked(held, due.Where(static row => row.Status == WorkStatus.Leased)), held.At).UpdateAsync(env.Token))
            let next = due
                .Where(static row => row.Status == WorkStatus.Ready)
                .OrderByDescending(static row => row.Priority)
                .ThenBy(static row => row.VisibleAt)
                .ThenBy(static row => row.Id)
                .Take(1)
            from leased in IO.liftVAsync(env => Unlocked(held, next)
                .Set(static row => row.Status, WorkStatus.Leased)
                .Set(static row => row.Attempts, static row => row.Attempts + 1)
                .Set(static row => row.Fence, static row => row.Fence + 1)
                .Set(static row => row.Holder, new WorkHolder(token, worker))
                .Set(static row => row.VisibleAt, held.At + lease)
                .Set(static row => row.HeartbeatAt, held.At)
                .UpdateWithOutputAsync(static (_, row) => row)
                .ToArrayAsync(env.Token))
            select toSeq(leased).Head.Map(row => new Lease<EncodedBytes, EncodedBytes>(row.Queue, row.Id, row.Partition, new DeliveryToken(row.Fence, token),
                new EncodedBytes(row.DataCodec, row.Data), row.Resume, row.Attempts, row.VisibleAt)));

    protected override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Statement(PostgresRole.Pooled, held => {
            (WorkStatus? status, Instant? visible, EncodedBytes? state, string? detail) = action switch {
                LeaseAction.Renew { Extension: var extension } => (default(WorkStatus?), held.At + extension, default(EncodedBytes), default(string)),
                LeaseAction.Checkpoint { State: var stated } => (null, default(Instant?), stated, null),
                LeaseAction.Finish { Outcome: WorkOutcome.Complete } => (WorkStatus.Completed, null, null, null),
                LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var why } } => (WorkStatus.Ready, held.At + delay, null, why.ValueUnsafe()),
                LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var why } } => (WorkStatus.DeadLettered, null, null, why),
                LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => (WorkStatus.Cancelled, null, null, null),
            };
            string work = $"{PostgresSources.Named(Mapping.GetEntityDescriptor(typeof(WorkRow)))}";
            return IO.liftAsync(env => held.Rows.ExecuteAsync<int>(
                    $"""
                    /* {nameof(UpdateLease)} */
                    WITH held AS (SELECT * FROM {work} WHERE queue = @queue AND id = @id FOR UPDATE SKIP LOCKED),
                    judged AS (
                        SELECT CASE
                            WHEN held.id IS NULL AND EXISTS (SELECT 1 FROM {work} WHERE queue = @queue AND id = @id) THEN {LeaseOutcome.Busy:D}
                            WHEN held.id IS NULL OR held.fence <> @fence THEN {LeaseOutcome.Lost:D}
                            WHEN held.status = {WorkStatus.Cancelled:D} THEN {LeaseOutcome.Cancelled:D}
                            WHEN held.status <> {WorkStatus.Leased:D} OR (held.holder ->> '{nameof(WorkHolder.Token)}')::uuid <> @token THEN {LeaseOutcome.Lost:D}
                            WHEN held.cancel_requested THEN {LeaseOutcome.Cancelled:D}
                            WHEN held.visible_at <= @now THEN {LeaseOutcome.Lost:D}
                            ELSE {LeaseOutcome.Applied:D} END AS outcome
                        FROM (SELECT 1) AS one LEFT JOIN held ON true),
                    applied AS (
                        UPDATE {work} AS work SET
                            status = CASE
                                WHEN outcome = {LeaseOutcome.Cancelled:D} THEN {WorkStatus.Cancelled:D}
                                WHEN @status = {WorkStatus.Ready:D} AND attempts >= max_attempts THEN {WorkStatus.DeadLettered:D}
                                ELSE COALESCE(@status, status) END,
                            holder = CASE WHEN outcome = {LeaseOutcome.Applied:D} AND @status IS NULL THEN holder END,
                            visible_at = COALESCE(@visible, visible_at),
                            heartbeat_at = @now,
                            checkpoint = COALESCE(@state, checkpoint),
                            checkpoint_codec = COALESCE(@codec, checkpoint_codec),
                            detail = COALESCE(@detail, detail)
                        FROM judged
                        WHERE queue = @queue AND id = @id AND status = {WorkStatus.Leased:D} AND outcome IN ({LeaseOutcome.Applied:D}, {LeaseOutcome.Cancelled:D}))
                    SELECT outcome FROM judged
                    """,
                    new {
                        queue,
                        id = id.To(),
                        token.Fence,
                        token.Token,
                        now = held.At,
                        status = (int?)status,
                        visible,
                        state = state?.Bytes.ToArray(),
                        codec = state?.Kind.Key,
                        detail,
                    },
                    env.Token))
                .Map(static outcome => (LeaseOutcome)outcome);
        });

    protected override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Statement(PostgresRole.Pooled, held => IO
            .liftAsync(env => (action switch {
                ReleaseAction.Cancel => Work(held, queue, Some(id))
                    .Where(static row => row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased)
                    .Set(static row => row.CancelRequested, static row => row.Status == WorkStatus.Leased)
                    .Set(static row => row.Status, static row => row.Status == WorkStatus.Ready ? WorkStatus.Cancelled : row.Status),
                ReleaseAction.Requeue { Delay: var delay } => Work(held, queue, Some(id))
                    .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                    .Set(static row => row.CancelRequested, value: false)
                    .Set(static row => row.Status, WorkStatus.Ready)
                    .Set(static row => row.Attempts, 0)
                    .Set(static row => row.VisibleAt, held.At + delay.IfNone(NodaTime.Duration.Zero)),
                ReleaseAction.Reclaim { StaleAfter: var staleAfter } => Reopened(
                    staleAfter.Map(span => held.At - span).Fold(
                        Work(held, queue, Some(id)).Where(static row => row.Status == WorkStatus.Leased),
                        (rows, silent) => rows.Where(row => row.VisibleAt <= held.At || row.HeartbeatAt <= silent)),
                    held.At),
            }).UpdateAsync(env.Token))
            .Map(static count => count > 0));

    protected override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Statement(PostgresRole.Read, held => IO
            .liftAsync(env => staleAfter
                .Map(span => held.At - span)
                .Fold(
                    status.Fold(Work(held, queue, id), static (rows, stated) => rows.Where(row => row.Status == stated)),
                    static (rows, silent) => rows.Where(row => row.HeartbeatAt <= silent))
                .OrderBy(static row => row.Id)
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new WorkItem<EncodedBytes, EncodedBytes>(row.Id, row.Partition, row.Status, new EncodedBytes(row.DataCodec, row.Data),
                row.Resume, Optional(row.Holder).Map(static holder => holder.Worker), Optional(row.HeartbeatAt), row.Attempts, row.MaxAttempts))));

    private static IUpdatable<WorkRow> Reopened(IQueryable<WorkRow> leased, Instant at)
        => leased
            .Set(static row => row.Status, static row => row.CancelRequested ? WorkStatus.Cancelled : row.Attempts < row.MaxAttempts ? WorkStatus.Ready : WorkStatus.DeadLettered)
            .Set(static row => row.Holder, default(WorkHolder))
            .Set(static row => row.VisibleAt, at)
            .Set(static row => row.Fence, static row => row.Fence + 1);

    private static IQueryable<WorkRow> Unlocked(PostgresLease held, IQueryable<WorkRow> rows) {
        IQueryable<WorkId> free = rows.AsPostgreSQL().ForUpdateSkipLockedHint().Select(static row => row.Id).AsCte();
        return held.Table<WorkRow>(nameof(Lease)).Where(row => free.Contains(row.Id));
    }

    private static IQueryable<WorkRow> Work(PostgresLease held, string queue, Option<WorkId> id = default, [CallerMemberName] string operation = "")
        => id.Fold(held.Table<WorkRow>(operation).Where(row => row.Queue == queue), static (rows, stated) => rows.Where(row => row.Id == stated));

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => PostgresSearch.Query(Sources, mode, filter, limit).Bind(body => Transacted(PostgresRole.Read, held => body(held.Rows)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>() => PostgresSearch.Rebuild<TRow>(Sources).Bind(Locked);

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Admitted(PostgresRole.Direct, ambient.Map(static held => held.Scope)).Map(_ => IO.pure(IO.pure(Sources.Notices.Heard(channel, prefix))));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Statement(PostgresRole.Pooled, held => IO
            .liftAsync(env => held.Rows.ExecuteAsync(
                "SELECT pg_notify(@channel, @payload)",
                new { channel = PostgresSources.Published(Sources.Address), payload = PostgresListener.Written(channel, message) },
                env.Token))
            .Map(static _ => Option<long>.None));

    // --- [FAULTS]

    private static readonly HashMap<string, DataReason> s_states = toHashMap(Seq<(DataReason Reason, Seq<string> States)>(
            (DataReason.Taken, [PostgresErrorCodes.UniqueViolation]),
            (DataReason.PreconditionFailed, [PostgresErrorCodes.NotNullViolation, PostgresErrorCodes.RestrictViolation, PostgresErrorCodes.ForeignKeyViolation,
                PostgresErrorCodes.CheckViolation, PostgresErrorCodes.ExclusionViolation]),
            (DataReason.Contended, [PostgresErrorCodes.SerializationFailure, PostgresErrorCodes.DeadlockDetected]),
            (DataReason.TimedOut, [PostgresErrorCodes.QueryCanceled, "25P03", "25P04"]),
            (DataReason.Unavailable, [PostgresErrorCodes.ReadOnlySqlTransaction]),
            (DataReason.SchemaBlocked, [PostgresErrorCodes.UndefinedTable, PostgresErrorCodes.UndefinedObject, PostgresErrorCodes.InvalidCatalogName]),
            (DataReason.AccessDenied, [PostgresErrorCodes.InsufficientPrivilege, PostgresErrorCodes.InvalidAuthorizationSpecification, PostgresErrorCodes.InvalidPassword]),
            (DataReason.Unsupported, [PostgresErrorCodes.FeatureNotSupported]))
        .Bind(static row => row.States.Map(state => (state, row.Reason))));

    internal static Error Faulted(Error error)
        => error.Is(Errors.TimedOut)
            ? Fault.Of(DataReason.Unavailable, typeof(PostgresAddress), inner: error)
            : error.Exception
                .Map(static thrown => thrown is MartenCommandException { InnerException: { } inner } ? inner : thrown)
                .Bind(thrown => (thrown switch {
                    PostgresException server => Some(s_states.Find(server.SqlState).IfNone(server.IsTransient ? DataReason.Unavailable : DataReason.Invalid)),
                    ExistingStreamIdCollisionException => Some(DataReason.Taken),
                    EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => Some(DataReason.Conflict),
                    EventDeserializationFailureException or UnknownEventTypeException => Some(DataReason.Unreadable),
                    NonExistentStreamException => Some(DataReason.NotFound),
                    SchemaMigrationException => Some(DataReason.SchemaBlocked),
                    NpgsqlException { IsTransient: true } => Some(DataReason.Unavailable),
                    LinqToDBConvertException => Some(DataReason.Corrupt),
                    LinqToDBException => Some(DataReason.Invalid),
                    _ => Option<DataReason>.None,
                }).Map(Error (reason) => Fault.Of(reason, thrown is PostgresException held ? (held.TableName, held.ConstraintName) : thrown.GetType(), inner: error)))
                .IfNone(error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class PostgresSql {
    [Sql.Expression("{0} ^@ {1}", ServerSideOnly = true, IsPredicate = true)]
    public static bool Prefixed(string key, string prefix) => throw new InvalidOperationException();

    [Sql.Expression("coalesce(octet_length({1}), octet_length({0}::text))::bigint", ServerSideOnly = true)]
    public static long ByteCount(string? json, byte[]? bytes) => throw new InvalidOperationException();
}
