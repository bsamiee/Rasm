using System.Data;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using JasperFx.Events;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Mapping;
using Marten;
using Marten.Events.Daemon.Coordination;
using Marten.Exceptions;
using Marten.Services;
using NodaTime;
using Npgsql;
using Pgvector;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Data.Server.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PostgresRole {
    Pooled,
    Read,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DocumentRow(string Collection, string Key, long Revision, int? SchemaVersion, string Codec, string? Json, byte[]? Bytes, Instant UpdatedAt) {
    internal Fin<Stored<EncodedBytes>> Decoded
        => (CodecKind.TryGet(Codec, out CodecKind? kind) ? Some(kind) : None)
            .Bind(held => (held == CodecKind.Json ? Optional(Json).Map(Encoding.UTF8.GetBytes) : Optional(Bytes)).Map(content => new Stored<EncodedBytes>(
                Key,
                new EncodedBytes(held, content),
                PostgresInterpreter.Stamped(Revision),
                UpdatedAt,
                content.LongLength,
                Optional(SchemaVersion))))
            .ToFin(Fault.Of(DataReason.Corrupt, (Collection, Key, Codec)));

    internal static DocumentRow Of(string collection, string key, EncodedBytes content, Option<int> version, Instant at)
        => new(
            collection,
            key,
            1,
            version.ToNullable(),
            content.Kind.Key,
            content.Kind == CodecKind.Json ? Encoding.UTF8.GetString(content.Bytes.Span) : null,
            content.Kind == CodecKind.Json ? null : content.Bytes.ToArray(),
            at);
}

internal sealed record ValueRow(string Keyspace, string Key, string Codec, byte[] Value, Instant? ExpiresAt) {
    internal Fin<EncodedBytes> Decoded
        => CodecKind.TryGet(Codec, out CodecKind? kind) ? new EncodedBytes(kind, Value) : Fault.Of(DataReason.Corrupt, (Keyspace, Key, Codec));
}

internal sealed record WorkRow(Guid Id, string Queue, string Partition, short Status, int Priority, byte[] Data, string DataCodec, byte[]? Checkpoint, string? CheckpointCodec, int Attempts,
    int MaxAttempts, Instant VisibleAt, long Fence, Guid? Token, Instant? LeaseUntil, string? OwnerHost, int? OwnerPid, Instant? OwnerStart, Instant? HeartbeatAt, string? DedupeKey,
    bool CancelRequested, string? Detail) {
    internal Fin<Lease<EncodedBytes, EncodedBytes>> Leased
        => (Decoded(DataCodec, Data),
                Optional(Checkpoint).Traverse(state => Decoded(CheckpointCodec, state)).As(),
                (from token in Optional(Token)
                 from until in Optional(LeaseUntil)
                 select (Token: token, Until: until)).ToFin(Fault.Of(DataReason.Corrupt, (Queue, Id))))
            .Apply((data, resume, held) => new Lease<EncodedBytes, EncodedBytes>(Queue, WorkId.Create(Id), Partition, new DeliveryToken(Fence, held.Token), data, resume, Attempts, held.Until))
            .As();

    internal Fin<WorkItem<EncodedBytes, EncodedBytes>> Item
        => (Decoded(DataCodec, Data), Optional(Checkpoint).Traverse(state => Decoded(CheckpointCodec, state)).As())
            .Apply((data, checkpoint) => new WorkItem<EncodedBytes, EncodedBytes>(
                WorkId.Create(Id),
                Partition,
                (WorkStatus)Status,
                data,
                checkpoint,
                from host in Optional(OwnerHost)
                from process in Optional(OwnerPid)
                from start in Optional(OwnerStart)
                select new WorkerId(host, process, start),
                Optional(HeartbeatAt),
                Attempts,
                MaxAttempts))
            .As();

    private Fin<EncodedBytes> Decoded(string? codec, byte[] bytes)
        => CodecKind.TryGet(codec, out CodecKind? kind) ? new EncodedBytes(kind, bytes) : Fault.Of(DataReason.Corrupt, (Queue, Id, Codec: codec));
}

file sealed record Enqueued(Guid Id, bool Created);

internal sealed record PostgresSources(PostgresAddress Address, NpgsqlDataSource Pooled, NpgsqlDataSource Direct, NpgsqlDataSource Read, Seq<NpgsqlDataSource> Owned, DataOptions Rows,
    MappingSchema Mapping, DocumentStore Events, Option<ProjectionCoordinator> Daemon) {
    internal static readonly IDataProvider Provider = PostgreSQLTools.GetDataProvider(PostgreSQLVersion.v19);
    internal static readonly Seq<(Type Row, string Table, Seq<string> Keys, string Channel)> Library = [
        (typeof(DocumentRow), "documents", [nameof(DocumentRow.Collection), nameof(DocumentRow.Key)], nameof(DocumentRow.Collection)),
        (typeof(ValueRow), "key_values", [nameof(ValueRow.Keyspace), nameof(ValueRow.Key)], nameof(ValueRow.Keyspace)),
        (typeof(WorkRow), "work", [nameof(WorkRow.Id)], nameof(WorkRow.Queue)),
    ];

    internal static IO<PostgresSources> Open(PostgresAddress address, IO<Instant> now)
        => from endpoint in IO.lift(() => address.Endpoint switch {
            PostgresEndpoint.Connections connections => Dialed(connections, address.JsonOptions),
            PostgresEndpoint.DataSources { Pooled: var pooled, Direct: var direct, Read: var read } => (Pooled: pooled, Direct: direct, Read: read, Owned: Seq<NpgsqlDataSource>()),
        })
           let direct = endpoint.Direct.IfNone(endpoint.Pooled)
           let mapping = new MappingSchema(address.Schema.IfNone(StoreSchema.Empty).Mapping, Mapped(address.DatabaseSchema))
           from marten in PostgresMarten.Open(address, direct, now)
               .IfFail(error => endpoint.Owned.MapM(static owned => IO.liftVAsync(() => owned.DisposeAsync().ToUnit())).Bind(_ => IO.fail<(DocumentStore Store, Option<ProjectionCoordinator> Daemon)>(error)))
           select new PostgresSources(
               address,
               endpoint.Pooled,
               direct,
               endpoint.Read.IfNone(() => endpoint.Pooled is NpgsqlMultiHostDataSource hosts ? hosts.WithTargetSession(TargetSessionAttributes.PreferStandby) : endpoint.Pooled),
               endpoint.Owned,
               new DataOptions().UseConnectionFactory(Provider, _ => endpoint.Pooled.CreateConnection()).UseMappingSchema(mapping),
               mapping,
               marten.Store,
               marten.Daemon);

    internal static string Quote(string name) => SchemaUtils.QuoteName(name, SchemaUtils.IdentifierUsage.General);

    internal static string Channeled(string channel)
        => Encoding.UTF8.GetByteCount(channel) switch {
            < 64 => channel,
            _ => Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(channel))),
        };

    internal static string SchemaOf(EntityDescriptor entity) => Optional(entity.SchemaName).IfNone("public");

    internal static string Qualified(EntityDescriptor entity) => $"{Quote(SchemaOf(entity))}.{Quote(entity.TableName)}";

    internal string Quoted<TRow>() where TRow : class => Qualified(Mapping.GetEntityDescriptor(typeof(TRow)));

    private static (NpgsqlDataSource Pooled, Option<NpgsqlDataSource> Direct, Option<NpgsqlDataSource> Read, Seq<NpgsqlDataSource> Owned) Dialed(
        PostgresEndpoint.Connections connections, Option<JsonSerializerOptions> json) {
        HashMap<string, NpgsqlDataSource> built = toHashMap(Seq(connections.Pooled).Concat(connections.Direct.ToSeq()).Concat(connections.Read.ToSeq()).Distinct().Map(text => (text, Built(text, json))));
        return (built[connections.Pooled], connections.Direct.Map(text => built[text]), connections.Read.Map(text => built[text]), toSeq(built.Values));
    }

    private static NpgsqlDataSource Built(string connection, Option<JsonSerializerOptions> json) {
        NpgsqlDataSourceBuilder builder = new(connection);
        _ = builder.UseNodaTime().UseVector();
        return json.Fold(builder, static (held, options) => held.ConfigureJsonOptions(options)).Build();
    }

    private static MappingSchema Mapped(string schema) {
        MappingSchema mapping = new();
        mapping.AddScalarType(typeof(Instant), DataType.DateTimeOffset);
        mapping.AddScalarType(typeof(Vector), DataType.Undefined);
        mapping.AddScalarType(typeof(HalfVector), DataType.Undefined);
        return Library
            .Fold(new FluentMappingBuilder(mapping), (fluent, table) => toSeq(table.Row.GetProperties()).Fold(
                fluent.HasAttribute(table.Row, new TableAttribute(table.Table) { Schema = schema }),
                (held, member) => held.HasAttribute(member, new ColumnAttribute(JsonNamingPolicy.SnakeCaseLower.ConvertName(member.Name)) {
                    IsPrimaryKey = table.Keys.Exists(key => key == member.Name),
                    PrimaryKeyOrder = table.Keys.TakeWhile(key => key != member.Name).Count,
                    DataType = member.Name is nameof(DocumentRow.Json) ? DataType.BinaryJson : DataType.Undefined,
                })))
            .Build()
            .MappingSchema;
    }
}

internal sealed record PostgresLease(NpgsqlConnection Connection, NpgsqlTransaction Transaction, DataConnection Rows, IDocumentSession Events, Instant At);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresInterpreter(IO<Instant> now, PostgresSources sources, Option<PostgresLease> lease) : StoreInterpreter(now) {
    private static readonly HashMap<string, DataReason> s_states = HashMap(
        (PostgresErrorCodes.UniqueViolation, DataReason.Taken),
        (PostgresErrorCodes.NotNullViolation, DataReason.PreconditionFailed),
        (PostgresErrorCodes.ForeignKeyViolation, DataReason.PreconditionFailed),
        (PostgresErrorCodes.CheckViolation, DataReason.PreconditionFailed),
        (PostgresErrorCodes.ExclusionViolation, DataReason.PreconditionFailed),
        (PostgresErrorCodes.SerializationFailure, DataReason.Conflict),
        (PostgresErrorCodes.DeadlockDetected, DataReason.Conflict),
        (PostgresErrorCodes.UndefinedTable, DataReason.SchemaBlocked),
        (PostgresErrorCodes.UndefinedObject, DataReason.SchemaBlocked),
        (PostgresErrorCodes.InvalidCatalogName, DataReason.SchemaBlocked),
        (PostgresErrorCodes.InsufficientPrivilege, DataReason.AccessDenied),
        (PostgresErrorCodes.InvalidAuthorizationSpecification, DataReason.AccessDenied),
        (PostgresErrorCodes.InvalidPassword, DataReason.AccessDenied),
        (PostgresErrorCodes.TooManyConnections, DataReason.Unavailable),
        (PostgresErrorCodes.LockNotAvailable, DataReason.Unavailable),
        (PostgresErrorCodes.QueryCanceled, DataReason.Unavailable),
        (PostgresErrorCodes.AdminShutdown, DataReason.Unavailable),
        (PostgresErrorCodes.CannotConnectNow, DataReason.Unavailable),
        (PostgresErrorCodes.FeatureNotSupported, DataReason.Unsupported));
    private const string Scoped = "queue = @queue AND (@partition::text IS NULL OR partition = @partition)";
    private const string Released = "token = NULL, lease_until = NULL, owner_host = NULL, owner_pid = NULL, owner_start = NULL";

    // --- [LIFECYCLE]

    internal PostgresSources Sources { get; } = sources;

    protected override MappingSchema Mapping => Sources.Mapping;

    public override ValueTask DisposeAsync()
        => new(PostgresMarten.Close(Sources)
            .Finally(Sources.Owned.MapM(static owned => IO.liftVAsync(() => owned.DisposeAsync().ToUnit())))
            .Bind(_ => IO.liftVAsync(() => base.DisposeAsync().ToUnit()))
            .RunAsync()
            .AsTask());

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.ReadTransaction or Scope.WriteTransaction => unit,
            Scope.Batch => base.Accepts(scope),
        };

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.ReadTransaction { Isolation: var isolation } => Held(PostgresRole.Read, isolation, held => IO.lift(() => plan(new PostgresInterpreter(Now, Sources, Some(held)))).Flatten()),
            Scope.WriteTransaction { Isolation: var isolation } => Held(PostgresRole.Pooled, isolation, held => IO.lift(() => plan(new PostgresInterpreter(Now, Sources, Some(held)))).Flatten()),
            Scope.Batch => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope))),
        };

    internal Fin<IO<IO<T>>> Leased<TStaged, T>(PostgresRole role, Func<PostgresLease, IO<TStaged>> stage, Func<TStaged, IO<T>> read)
        => lease.Match<IO<IO<T>>>(
            Some: held => stage(held).MapFail(Faulted).Map(staged => read(staged).MapFail(Faulted)),
            None: () => Held(role, IsolationLevel.ReadCommitted, held => stage(held).Map(read)).Map(static value => IO.pure(value)));

    internal Fin<IO<IO<T>>> Leased<T>(PostgresRole role, Func<PostgresLease, IO<T>> run) => Leased(role, run, static held => IO.pure(held));

    internal Fin<IO<IO<T>>> Direct<T>(Func<NpgsqlConnection, IO<T>> run)
        => Fault.Unless(lease.IsNone, DataReason.Unsupported, (Engine: GetType(), Scope: typeof(Scope)))
            .Map(_ => useAsync(IO.liftVAsync(env => Sources.Direct.OpenConnectionAsync(env.Token))).Bind(run).Bracket().MapFail(Faulted).Map(static value => IO.pure(value)));

    internal static IO<int> Executed(NpgsqlConnection connection, string statement)
        => useAsync(IO.lift(() => new NpgsqlCommand(statement, connection))).Bind(static command => IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token))).Bracket();

    private IO<T> Held<T>(PostgresRole role, IsolationLevel isolation, Func<PostgresLease, IO<IO<T>>> stage)
        => (from connection in useAsync(IO.liftVAsync(env => (role switch {
            PostgresRole.Pooled => Sources.Pooled,
            PostgresRole.Read => Sources.Read,
        }).OpenConnectionAsync(env.Token)))
            from transaction in useAsync(IO.liftVAsync(env => connection.BeginTransactionAsync(
                isolation,
                role switch {
                    PostgresRole.Pooled => NpgsqlTransactionOptions.None,
                    PostgresRole.Read => NpgsqlTransactionOptions.ReadOnly,
                },
                env.Token)))
            from rows in useAsync(IO.lift(() => new DataConnection(Sources.Rows.UseTransaction(PostgresSources.Provider, transaction))))
            from events in useAsync(IO.lift(() => Sources.Events.LightweightSession(SessionOptions.ForTransaction(transaction))))
            from at in Now
            from read in stage(new PostgresLease(connection, transaction, rows, events, at))
            from saved in IO.liftAsync(env => events.SaveChangesAsync(env.Token).ToUnit())
            from value in read
            from committed in IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit())
            select value)
            .Bracket()
            .MapFail(Faulted);

    // --- [DOCUMENTS]

    internal static Revision Stamped(long revision) => Revision.Create(revision.ToString(CultureInfo.InvariantCulture));

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Leased(PostgresRole.Read, held => IO.liftAsync(env => held.Rows.GetTable<DocumentRow>().Where(row => row.Collection == collection && row.Key == key).ToArrayAsync(env.Token))
            .Bind(static rows => IO.lift(() => toSeq(rows).Head.Traverse(static row => row.Decoded).As())));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Revised(when, (Collection: collection, Key: key)).Bind(expected => Leased(PostgresRole.Pooled, held =>
            from written in Put(held, DocumentRow.Of(collection, key, content, version, held.At), when, expected)
            from revision in written.Head.Match(Some: static revision => IO.pure(Stamped(revision)), None: () => Unmet<Revision>(held, collection, key, when))
            select revision));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => (Fault.Unless(!when.Exists(static held => held is Precondition.Absent), DataReason.Invalid, (Collection: collection, Key: key, When: when)), Revised(when, (Collection: collection, Key: key)))
            .Apply(static (_, expected) => expected)
            .As()
            .Bind(expected => Leased(PostgresRole.Pooled, held =>
                from deleted in IO.liftVAsync(env => expected
                    .Fold(held.Rows.GetTable<DocumentRow>().Where(row => row.Collection == collection && row.Key == key), static (rows, revision) => rows.Where(row => row.Revision == revision))
                    .DeleteWithOutputAsync(static row => row.Revision)
                    .ToArrayAsync(env.Token))
                from removed in (deleted, when.IsNone) switch {
                    ([], false) => Unmet<bool>(held, collection, key, when),
                    (var rows, _) => IO.pure(rows.Length > 0),
                }
                select removed));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Leased(PostgresRole.Read, held => IO.liftAsync(env => limit
                .Fold(
                    prefix
                        .Fold(held.Rows.GetTable<DocumentRow>().Where(row => row.Collection == collection), static (rows, stated) => rows.Where(row => PostgresSql.Prefixed(row.Key, stated)))
                        .OrderBy(static row => row.Key)
                        .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, ByteCount = PostgresSql.ByteCount(row.Json, row.Bytes) }),
                    static (rows, count) => rows.Take(count))
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new Stored<Unit>(row.Key, unit, Stamped(row.Revision), row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)))));

    private static Fin<Option<long>> Revised(Option<Precondition> when, object subject)
        => when
            .Traverse(held => held switch {
                Precondition.Matching { Revision: var revision } => long.TryParse(revision.To(), NumberStyles.None, CultureInfo.InvariantCulture, out long parsed)
                    ? Fin.Succ(Some(parsed))
                    : Fault.Of(DataReason.Invalid, (Subject: subject, Revision: revision)),
                Precondition.AtVersion { Version: var stated } => Fin.Succ(Some(stated)),
                Precondition.Absent or Precondition.Exists => Fin.Succ(Option<long>.None),
            })
            .As()
            .Map(static held => held.Flatten());

    private IO<Seq<long>> Put(PostgresLease held, DocumentRow row, Option<Precondition> when, Option<long> expected)
        => when.Match(
            None: () => Inserted(held, row, "DO UPDATE SET revision = stored.revision + 1, schema_version = EXCLUDED.schema_version, codec = EXCLUDED.codec, json = EXCLUDED.json, bytes = EXCLUDED.bytes, updated_at = EXCLUDED.updated_at"),
            Some: stated => stated switch {
                Precondition.Absent => Inserted(held, row, "DO NOTHING"),
                Precondition.Exists or Precondition.Matching or Precondition.AtVersion => IO.liftVAsync(env => expected
                        .Fold(held.Rows.GetTable<DocumentRow>().Where(stored => stored.Collection == row.Collection && stored.Key == row.Key), static (rows, revision) => rows.Where(stored => stored.Revision == revision))
                        .Set(static stored => stored.Revision, static stored => stored.Revision + 1)
                        .Set(static stored => stored.SchemaVersion, row.SchemaVersion)
                        .Set(static stored => stored.Codec, row.Codec)
                        .Set(static stored => stored.Json, row.Json)
                        .Set(static stored => stored.Bytes, row.Bytes)
                        .Set(static stored => stored.UpdatedAt, row.UpdatedAt)
                        .UpdateWithOutputAsync(static (deleted, inserted) => inserted.Revision)
                        .ToArrayAsync(env.Token))
                    .Map(static revisions => toSeq(revisions)),
            });

    private IO<Seq<long>> Inserted(PostgresLease held, DocumentRow row, string conflict)
        => IO.liftAsync(env => held.Rows.QueryToArrayAsync<long>(
                $"""
                INSERT INTO {Sources.Quoted<DocumentRow>()} AS stored (collection, key, revision, schema_version, codec, json, bytes, updated_at)
                VALUES (@collection, @key, 1, @version, @codec, @json, @bytes, @at)
                ON CONFLICT (collection, key) {conflict}
                RETURNING revision
                """,
                env.Token,
                new DataParameter("collection", row.Collection),
                new DataParameter("key", row.Key),
                new DataParameter("version", row.SchemaVersion, DataType.Int32),
                new DataParameter("codec", row.Codec),
                new DataParameter("json", row.Json, DataType.BinaryJson),
                new DataParameter("bytes", row.Bytes, DataType.VarBinary),
                new DataParameter("at", row.UpdatedAt, DataType.DateTimeOffset)))
            .Map(static revisions => toSeq(revisions));

    private static IO<T> Unmet<T>(PostgresLease held, string collection, string key, Option<Precondition> when)
        => when.Exists(static stated => stated is Precondition.Absent)
            ? IO.fail<T>(Fault.Of(DataReason.Taken, (Collection: collection, Key: key)))
            : IO.liftAsync(env => held.Rows.GetTable<DocumentRow>().AnyAsync(row => row.Collection == collection && row.Key == key, env.Token))
                .Bind(present => IO.fail<T>(Fault.Of(present ? DataReason.Conflict : DataReason.NotFound, (Collection: collection, Key: key))));

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key)
        => Leased(PostgresRole.Read, held => IO.liftAsync(env => Live(held).Where(row => row.Keyspace == keyspace && row.Key == key).ToArrayAsync(env.Token))
            .Bind(static rows => IO.lift(() => toSeq(rows).Head.Traverse(static row => row.Decoded).As())));

    protected override Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Versionless(when, (Keyspace: keyspace, Key: key)).Bind(_ => Leased(PostgresRole.Pooled, held => Written(
            held,
            new ValueRow(keyspace, key, value.Kind.Key, value.Bytes.ToArray(), expiry.Map(span => held.At + span).ToNullable()),
            when)));

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => (Fault.Unless(!when.Exists(static held => held is Precondition.Absent), DataReason.Invalid, (Keyspace: keyspace, Key: key, When: when)), Versionless(when, (Keyspace: keyspace, Key: key)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Leased(PostgresRole.Pooled, held => IO.liftAsync(env => Live(held).Where(row => row.Keyspace == keyspace && row.Key == key).DeleteAsync(env.Token))
                .Bind(count => (count, when.IsNone) switch {
                    (0, false) => IO.fail<bool>(Fault.Of(DataReason.NotFound, (Keyspace: keyspace, Key: key))),
                    _ => IO.pure(count > 0),
                })));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Leased(PostgresRole.Read, held => IO.liftAsync(env => limit
                .Fold(
                    prefix.Fold(Live(held).Where(row => row.Keyspace == keyspace), static (rows, stated) => rows.Where(row => PostgresSql.Prefixed(row.Key, stated)))
                        .OrderBy(static row => row.Key)
                        .Select(static row => row.Key),
                    static (rows, count) => rows.Take(count))
                .ToArrayAsync(env.Token))
            .Map(static keys => toSeq(keys)));

    private static IQueryable<ValueRow> Live(PostgresLease held) => held.Rows.GetTable<ValueRow>().Where(row => row.ExpiresAt == null || row.ExpiresAt > held.At);

    private IO<Unit> Written(PostgresLease held, ValueRow row, Option<Precondition> when)
        => when.Match(
                None: () => Upserted(held, row, string.Empty),
                Some: stated => stated switch {
                    Precondition.Absent => Upserted(held, row, "WHERE stored.expires_at <= @at"),
                    Precondition.Exists or Precondition.Matching or Precondition.AtVersion => IO.liftAsync(env => Live(held)
                        .Where(stored => stored.Keyspace == row.Keyspace && stored.Key == row.Key)
                        .Set(static stored => stored.Codec, row.Codec)
                        .Set(static stored => stored.Value, row.Value)
                        .Set(static stored => stored.ExpiresAt, row.ExpiresAt)
                        .UpdateAsync(env.Token)),
                })
            .Bind(count => count > 0
                ? IO.pure(unit)
                : IO.fail<Unit>(Fault.Of(when.Exists(static stated => stated is Precondition.Absent) ? DataReason.Taken : DataReason.NotFound, (row.Keyspace, row.Key))));

    private IO<int> Upserted(PostgresLease held, ValueRow row, string condition)
        => IO.liftAsync(env => held.Rows.ExecuteAsync(
            $"""
            INSERT INTO {Sources.Quoted<ValueRow>()} AS stored (keyspace, key, codec, value, expires_at)
            VALUES (@keyspace, @key, @codec, @value, @expires)
            ON CONFLICT (keyspace, key) DO UPDATE SET codec = EXCLUDED.codec, value = EXCLUDED.value, expires_at = EXCLUDED.expires_at {condition}
            """,
            env.Token,
            new DataParameter("keyspace", row.Keyspace),
            new DataParameter("key", row.Key),
            new DataParameter("codec", row.Codec),
            new DataParameter("value", row.Value, DataType.VarBinary),
            new DataParameter("expires", row.ExpiresAt, DataType.DateTimeOffset),
            new DataParameter("at", held.At, DataType.DateTimeOffset)));

    private Fin<Unit> Versionless(Option<Precondition> when, object subject)
        => Fault.Unless(!when.Exists(static held => held is Precondition.Matching or Precondition.AtVersion), DataReason.Unsupported, (Engine: GetType(), Subject: subject, When: when));

    // --- [ROWS]

    protected override Fin<IO<DataConnection>> Connection(Option<Scope> scope)
        => lease.Match(Some: static held => IO.pure(held.Rows), None: () => IO.lift(() => new DataConnection(Sources.Rows)));

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit, Option<Scope> scope)
        => SelectOn(Mapping, where, order, limit).Bind(body => Leased(PostgresRole.Read, held => body(held.Rows)));

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => WriteOn(mode, rows).Bind(body => Leased(PostgresRole.Pooled, held => body(held.Rows)));

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => UpdateOn(Mapping, where, updates).Bind(body => Leased(PostgresRole.Pooled, held => body(held.Rows)));

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => DeleteOn(Mapping, where).Bind(body => Leased(PostgresRole.Pooled, held => body(held.Rows)));

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => PostgresSchema.Apply(this, mode);

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags)
        => PostgresMarten.Append(this, stream, events, when, tags);

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence, Option<int> limit)
        => PostgresMarten.Read<TEvent>(this, stream, tags, fromSequence, limit);

    // --- [QUEUES]

    protected override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Leased(PostgresRole.Pooled, held => IO.liftAsync(env => held.Rows.QueryToArrayAsync<Enqueued>(
                $"""
                INSERT INTO {Sources.Quoted<WorkRow>()} (queue, partition, status, priority, data, data_codec, attempts, max_attempts, visible_at, fence, dedupe_key, cancel_requested)
                VALUES (@queue, @partition, {WorkStatus.Ready:D}, @priority, @data, @codec, 0, @max, @visible, 0, @dedupe, false)
                ON CONFLICT (queue, partition, dedupe_key) WHERE dedupe_key IS NOT NULL AND status IN ({WorkStatus.Ready:D}, {WorkStatus.Leased:D})
                DO SELECT RETURNING WITH (OLD AS o) id AS "{nameof(Enqueued.Id)}", (o.id IS NULL) AS "{nameof(Enqueued.Created)}"
                """,
                env.Token,
                new DataParameter(nameof(queue), queue),
                new DataParameter(nameof(partition), partition),
                new DataParameter(nameof(priority), priority),
                new DataParameter(nameof(data), data.Bytes.ToArray()),
                new DataParameter("codec", data.Kind.Key),
                new DataParameter("max", maxAttempts),
                new DataParameter("visible", held.At + delay.IfNone(NodaTime.Duration.Zero), DataType.DateTimeOffset),
                new DataParameter("dedupe", dedupeKey.ValueUnsafe(), DataType.NVarChar)))
            .Bind(static rows => IO.lift(() => toSeq(rows).Head
                .Map(static row => new WriteOutcome<WorkId>(WorkId.Create(row.Id), !row.Created))
                .ToFin(Fault.Of(DataReason.Unavailable, typeof(WorkRow))))));

    protected override Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Leased(PostgresRole.Pooled, held => IO.liftAsync(env => held.Rows.QueryToArrayAsync<WorkRow>(
                $"""
                WITH spent AS (
                    UPDATE {Sources.Quoted<WorkRow>()} SET status = {WorkStatus.DeadLettered:D}, fence = fence + 1, {Released}
                    WHERE id IN (
                        SELECT id FROM {Sources.Quoted<WorkRow>()}
                        WHERE {Scoped} AND status = {WorkStatus.Leased:D} AND lease_until <= @now AND attempts >= max_attempts
                        FOR UPDATE SKIP LOCKED)),
                ready AS (
                    SELECT id, priority, visible_at AS since FROM {Sources.Quoted<WorkRow>()}
                    WHERE {Scoped} AND status = {WorkStatus.Ready:D} AND visible_at <= @now
                    ORDER BY priority DESC, visible_at, id
                    LIMIT 1 FOR UPDATE SKIP LOCKED),
                lapsed AS (
                    SELECT id, priority, lease_until AS since FROM {Sources.Quoted<WorkRow>()}
                    WHERE {Scoped} AND status = {WorkStatus.Leased:D} AND lease_until <= @now AND attempts < max_attempts
                    ORDER BY lease_until, id
                    LIMIT 1 FOR UPDATE SKIP LOCKED),
                picked AS (SELECT id FROM (SELECT * FROM ready UNION ALL SELECT * FROM lapsed) AS candidate ORDER BY priority DESC, since, id LIMIT 1)
                UPDATE {Sources.Quoted<WorkRow>()} AS held SET
                    status = {WorkStatus.Leased:D},
                    attempts = held.attempts + 1,
                    fence = held.fence + 1,
                    token = uuidv7(),
                    lease_until = @until,
                    owner_host = @host,
                    owner_pid = @process,
                    owner_start = @start,
                    heartbeat_at = @now
                FROM picked WHERE held.id = picked.id
                RETURNING held.*
                """,
                env.Token,
                new DataParameter(nameof(queue), queue),
                new DataParameter(nameof(partition), partition.ValueUnsafe(), DataType.NVarChar),
                new DataParameter("now", held.At, DataType.DateTimeOffset),
                new DataParameter("until", held.At + lease, DataType.DateTimeOffset),
                new DataParameter("host", worker.Host),
                new DataParameter("process", worker.ProcessId),
                new DataParameter("start", worker.ProcessStart, DataType.DateTimeOffset)))
            .Bind(static rows => IO.lift(() => toSeq(rows).Head.Traverse(static row => row.Leased).As())));

    protected override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Leased(PostgresRole.Pooled, held => {
            (short? Status, Instant? Until, Instant? Visible, byte[]? State, string? Codec, string? Detail) lowered = Lowered(action, held.At);
            return IO.liftAsync(env => held.Rows.ExecuteAsync<int>(
                $"""
                WITH held AS (SELECT * FROM {Sources.Quoted<WorkRow>()} WHERE queue = @queue AND id = @id FOR UPDATE SKIP LOCKED),
                judged AS (
                    SELECT CASE
                        WHEN NOT EXISTS (SELECT 1 FROM {Sources.Quoted<WorkRow>()} WHERE queue = @queue AND id = @id) THEN {LeaseOutcome.Lost:D}
                        WHEN held.id IS NULL THEN {LeaseOutcome.Busy:D}
                        WHEN held.status = {WorkStatus.Cancelled:D} OR held.cancel_requested THEN {LeaseOutcome.Cancelled:D}
                        WHEN held.status <> {WorkStatus.Leased:D} OR held.fence <> @fence OR held.token <> @token OR held.lease_until <= @now THEN {LeaseOutcome.Lost:D}
                        ELSE {LeaseOutcome.Applied:D} END AS outcome
                    FROM (SELECT 1) AS one LEFT JOIN held ON true),
                verdict AS (SELECT outcome, (outcome = {LeaseOutcome.Cancelled:D} OR @status::smallint IS NOT NULL) AS released FROM judged),
                applied AS (
                    UPDATE {Sources.Quoted<WorkRow>()} AS work SET
                        status = CASE
                            WHEN verdict.outcome = {LeaseOutcome.Cancelled:D} THEN {WorkStatus.Cancelled:D}
                            WHEN @status::smallint = {WorkStatus.Ready:D} AND work.attempts >= work.max_attempts THEN {WorkStatus.DeadLettered:D}
                            ELSE COALESCE(@status::smallint, work.status) END,
                        visible_at = COALESCE(@visible::timestamptz, work.visible_at),
                        lease_until = CASE WHEN verdict.released THEN NULL ELSE COALESCE(@until::timestamptz, work.lease_until) END,
                        token = CASE WHEN verdict.released THEN NULL ELSE work.token END,
                        owner_host = CASE WHEN verdict.released THEN NULL ELSE work.owner_host END,
                        owner_pid = CASE WHEN verdict.released THEN NULL ELSE work.owner_pid END,
                        owner_start = CASE WHEN verdict.released THEN NULL ELSE work.owner_start END,
                        heartbeat_at = @now,
                        checkpoint = COALESCE(@state::bytea, work.checkpoint),
                        checkpoint_codec = COALESCE(@codec::text, work.checkpoint_codec),
                        detail = COALESCE(@detail::text, work.detail)
                    FROM verdict
                    WHERE work.queue = @queue AND work.id = @id AND verdict.outcome IN ({LeaseOutcome.Applied:D}, {LeaseOutcome.Cancelled:D}))
                SELECT outcome FROM verdict
                """,
                env.Token,
                new DataParameter(nameof(queue), queue),
                new DataParameter(nameof(id), id.To()),
                new DataParameter("fence", token.Fence),
                new DataParameter(nameof(token), token.Token),
                new DataParameter("now", held.At, DataType.DateTimeOffset),
                new DataParameter("status", lowered.Status, DataType.Int16),
                new DataParameter("until", lowered.Until, DataType.DateTimeOffset),
                new DataParameter("visible", lowered.Visible, DataType.DateTimeOffset),
                new DataParameter("state", lowered.State, DataType.VarBinary),
                new DataParameter("codec", lowered.Codec, DataType.NVarChar),
                new DataParameter("detail", lowered.Detail, DataType.NVarChar)))
                .Map(static outcome => (LeaseOutcome)outcome);
        });

    protected override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Leased(PostgresRole.Pooled, held => IO.liftAsync(env => held.Rows.QueryToArrayAsync<Guid>(
                action switch {
                    ReleaseAction.Cancel => $"""
                        UPDATE {Sources.Quoted<WorkRow>()}
                        SET status = CASE status WHEN {WorkStatus.Ready:D} THEN {WorkStatus.Cancelled:D} ELSE status END, cancel_requested = cancel_requested OR status = {WorkStatus.Leased:D}
                        WHERE queue = @queue AND id = @id AND status IN ({WorkStatus.Ready:D}, {WorkStatus.Leased:D})
                        RETURNING id
                        """,
                    ReleaseAction.Requeue => $"""
                        UPDATE {Sources.Quoted<WorkRow>()}
                        SET status = {WorkStatus.Ready:D}, attempts = 0, visible_at = @at, cancel_requested = false
                        WHERE queue = @queue AND id = @id AND status IN ({WorkStatus.Completed:D}, {WorkStatus.DeadLettered:D}, {WorkStatus.Cancelled:D})
                        RETURNING id
                        """,
                    ReleaseAction.Reclaim => $"""
                        UPDATE {Sources.Quoted<WorkRow>()}
                        SET status = {WorkStatus.Ready:D}, fence = fence + 1, {Released}, visible_at = @now
                        WHERE queue = @queue AND id = @id AND status = {WorkStatus.Leased:D} AND (@at::timestamptz IS NULL OR lease_until <= @now OR heartbeat_at <= @at)
                        RETURNING id
                        """,
                },
                env.Token,
                new DataParameter(nameof(queue), queue),
                new DataParameter(nameof(id), id.To()),
                new DataParameter("now", held.At, DataType.DateTimeOffset),
                new DataParameter(
                    "at",
                    action switch {
                        ReleaseAction.Cancel => default(Instant?),
                        ReleaseAction.Requeue { Delay: var delay } => held.At + delay.IfNone(NodaTime.Duration.Zero),
                        ReleaseAction.Reclaim { StaleAfter: var staleAfter } => staleAfter.Map(span => held.At - span).ToNullable(),
                    },
                    DataType.DateTimeOffset)))
            .Map(static changed => changed.Length > 0));

    protected override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Leased(PostgresRole.Read, held => IO.liftAsync(env => staleAfter
                .Fold(
                    status.Fold(
                        id.Fold(held.Rows.GetTable<WorkRow>().Where(row => row.Queue == queue), static (rows, stated) => rows.Where(row => row.Id == stated.To())),
                        static (rows, stated) => rows.Where(row => row.Status == (short)stated)),
                    (rows, span) => rows.Where(row => row.HeartbeatAt <= held.At - span))
                .OrderBy(static row => row.Id)
                .ToArrayAsync(env.Token))
            .Bind(static rows => IO.lift(() => toSeq(rows).Traverse(static row => row.Item).As())));

    private static (short? Status, Instant? Until, Instant? Visible, byte[]? State, string? Codec, string? Detail) Lowered(LeaseAction action, Instant at)
        => action switch {
            LeaseAction.Renew { Extension: var extension } => (null, at + extension, null, null, null, null),
            LeaseAction.Checkpoint { State: var state } => (null, null, null, state.Bytes.ToArray(), state.Kind.Key, null),
            LeaseAction.Finish { Outcome: WorkOutcome.Complete } => ((short)WorkStatus.Completed, null, null, null, null, null),
            LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var detail } } => ((short)WorkStatus.Ready, null, at + delay, null, null, detail.ValueUnsafe()),
            LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var detail } } => ((short)WorkStatus.DeadLettered, null, null, null, null, detail),
            LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => ((short)WorkStatus.Cancelled, null, null, null, null, null),
        };

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) => PostgresSearch.Query(this, mode, filter, limit);

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>() => PostgresSearch.Rebuild<TRow>(this);

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Fault.Unless(lease.IsNone, DataReason.Unsupported, (Engine: GetType(), Channel: channel)).Map(_ => IO.pure(IO.pure(Source.lift(NoticesAsync(channel, prefix)))));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Leased(PostgresRole.Pooled, held => IO
            .liftAsync(env => held.Rows.ExecuteAsync("SELECT pg_notify(@channel, @message)", env.Token, new DataParameter(nameof(channel), PostgresSources.Channeled(channel)), new DataParameter(nameof(message), message)))
            .Map(static _ => Option<long>.None));

    private async IAsyncEnumerable<ChangeNotice> NoticesAsync(string channel, Option<string> prefix, [EnumeratorCancellation] CancellationToken token = default) {
        Channel<ChangeNotice> notices = Channel.CreateUnbounded<ChangeNotice>();
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO env = EnvIO.New(token: stop.Token);
        Task listening = Listening(channel, notices.Writer).RunAsync(env).AsTask();
        try {
            await foreach (ChangeNotice notice in notices.Reader.ReadAllAsync(token).ConfigureAwait(false)) {
                if (NoticePayload.Passes(notice, prefix)) {
                    yield return notice;
                }
            }
        } finally {
            await stop.CancelAsync().ConfigureAwait(false);
            await listening.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    private IO<Unit> Listening(string channel, ChannelWriter<ChangeNotice> notices)
        => (from connection in useAsync(IO.liftVAsync(env => Sources.Direct.OpenConnectionAsync(env.Token)))
            from heard in IO.lift(() => {
                connection.Notification += (_, notice) => notices.TryWrite(NoticePayload.Decoded(channel, notice.Payload, Now.Run()));
                return unit;
            })
            from listened in Executed(connection, $"LISTEN {PostgresSources.Quote(PostgresSources.Channeled(channel))}")
            from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
            select unit)
            .Bracket()
            .IfFail(error => IO
                .lift(() => error.Is(Errors.Cancelled) || notices.TryWrite(new ChangeNotice(channel, string.Empty, ChangeKind.Invalidated, None, Now.Run())))
                .Bind(_ => IO.fail<Unit>(Faulted(error))))
            .RetryWhile(Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30)), static error => !error.Is(Errors.Cancelled));

    // --- [FAULTS]

    internal static Error Faulted(Error error)
        => error.Exception
            .Map(static thrown => thrown is MartenCommandException { InnerException: { } inner } ? inner : thrown)
            .Bind(thrown => (thrown switch {
                PostgresException postgres => Some(s_states.Find(postgres.SqlState).IfNone(DataReason.Invalid)),
                ExistingStreamIdCollisionException => Some(DataReason.Taken),
                EventStreamUnexpectedMaxEventIdException or DcbConcurrencyException or ConcurrentUpdateException or StreamLockedException => Some(DataReason.Conflict),
                EventDeserializationFailureException or UnknownEventTypeException => Some(DataReason.Unreadable),
                NonExistentStreamException => Some(DataReason.NotFound),
                SchemaMigrationException => Some(DataReason.SchemaBlocked),
                NpgsqlException { IsTransient: true } or TimeoutException => Some(DataReason.Unavailable),
                LinqToDBException => Some(DataReason.Invalid),
                _ => Option<DataReason>.None,
            }).Map(Error (reason) => Fault.Of(
                reason,
                thrown switch {
                    PostgresException postgres => (postgres.TableName, postgres.ConstraintName),
                    _ => thrown.GetType(),
                },
                inner: error)))
            .IfNone(error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class PostgresSql {
    [Sql.Expression("{0} ^@ {1}", ServerSideOnly = true, IsPredicate = true)]
    public static bool Prefixed(string key, string prefix) => throw new InvalidOperationException();

    [Sql.Expression("coalesce(octet_length({1}), octet_length({0}::text))::bigint", ServerSideOnly = true)]
    public static long ByteCount(string? json, byte[]? bytes) => throw new InvalidOperationException();
}
