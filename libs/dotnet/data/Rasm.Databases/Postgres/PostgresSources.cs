using System.Buffers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using JasperFx;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using Marten;
using Marten.Events.Daemon.Coordination;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Pgvector;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Databases.Postgres;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ScopedTimeProvider(TimeProvider fallback) : TimeProvider {
    private readonly AsyncLocal<DateTimeOffset?> _current = new();

    public override DateTimeOffset GetUtcNow() => _current.Value ?? fallback.GetUtcNow();

    internal IO<T> Run<T>(Instant at, IO<T> work)
        => IO.liftVAsync(async env => {
            DateTimeOffset? prior = _current.Value;
            _current.Value = at.ToDateTimeOffset();
            try {
                return await work.RunAsync(env).ConfigureAwait(false);
            } finally {
                _current.Value = prior;
            }
        });
}

internal sealed class PostgresSources(PostgresAddress address, StoreSchema schema, MappingSchema mapping, DataOptions options, SqlDialect dialect, NpgsqlDataSource direct,
    NpgsqlDataSource pooled, NpgsqlDataSource read, Option<NpgsqlDataSource> standby, IDocumentStore events, ScopedTimeProvider clock, Option<ProjectionCoordinator> daemon,
    PostgresListener notices, IO<Unit> close) : IAsyncDisposable {
    internal PostgresAddress Address { get; } = address;
    internal StoreSchema Schema { get; } = schema;
    internal MappingSchema Mapping { get; } = mapping;
    internal DataOptions Options { get; } = options;
    internal SqlDialect Dialect { get; } = dialect;
    internal NpgsqlDataSource Direct { get; } = direct;
    internal Option<NpgsqlDataSource> Standby { get; } = standby;
    internal IDocumentStore Events { get; } = events;
    internal ScopedTimeProvider Clock { get; } = clock;
    internal Option<ProjectionCoordinator> Daemon { get; } = daemon;
    internal PostgresListener Notices { get; } = notices;

    private const int MaxIdentifierBytes = 63;
    private static readonly SearchValues<char> s_slot = SearchValues.Create("abcdefghijklmnopqrstuvwxyz0123456789_");
    private static readonly MappingSchema s_scalars = new();

    static PostgresSources() {
        Seq<(Type Type, DataType Kind, string? Db)> scalars = [
            (typeof(char), DataType.Text, null), (typeof(double), DataType.Double, "double precision"),
            (typeof(Instant), DataType.DateTimeOffset, null), (typeof(OffsetDateTime), DataType.DateTimeOffset, null),
            (typeof(LocalDateTime), DataType.DateTime2, null), (typeof(LocalDate), DataType.Date, null),
            (typeof(LocalTime), DataType.Time, "time without time zone"), (typeof(NodaTime.Duration), DataType.Interval, null),
            (typeof(Interval), DataType.Udt, "tstzrange"), (typeof(DateInterval), DataType.Udt, "daterange"),
            (typeof(NpgsqlTid), DataType.Udt, "tid"), (typeof(NpgsqlLogSequenceNumber), DataType.Udt, "pg_lsn"),
            (typeof(Vector), DataType.Udt, "vector"), (typeof(HalfVector), DataType.Udt, "halfvec"),
            (typeof(SparseVector), DataType.Udt, "sparsevec"), (typeof(ReadOnlyMemory<float>), DataType.Udt, "vector"),
        ];
        _ = scalars.Iter(static row => s_scalars.AddScalarType(row.Type, new SqlDataType(new DbDataType(row.Type, row.Kind, row.Db))));
        _ = s_scalars
            .SetConverter<Period, NodaTime.Duration>(static period => period.ToDuration())
            .SetConverter<Instant, OffsetDateTime>(static at => at.WithOffset(Offset.Zero))
            .SetConverter<ReadOnlyMemory<float>, DataParameter>(static embedding => new DataParameter(name: null, new Vector(embedding), DataType.Undefined))
            .SetConverter<Vector, ReadOnlyMemory<float>>(static embedding => embedding.Memory);
    }

    internal static IDataProvider Provider { get; } = PostgreSQLTools.GetDataProvider(PostgreSQLVersion.v19);
    internal Atom<(Option<WalFence> Fence, long Observed, bool UnknownCommit)> Written { get; } = Atom((Option<WalFence>.None, 0L, false));
    internal Atom<long> RequiredFence { get; } = Atom(0L);
    internal bool Replicated => Standby.IsSome;

    internal NpgsqlDataSource this[SqlAccess access]
        => access switch {
            SqlAccess.Read => read,
            SqlAccess.Write => pooled,
            SqlAccess.Direct => Direct,
        };

    // --- [LIFECYCLE]

    internal static IO<PostgresSources> Open(PostgresAddress address, IO<Instant> now)
        => IO.lift(static () => Atom(IO.pure(unit))).Using(release => {
            IO<T> Own<T>(Func<T> create) where T : IAsyncDisposable
                => IO.lift(() => {
                    T resource = create();
                    _ = release.Swap(rest => IO.liftVAsync(() => resource.DisposeAsync().ToUnit()).Ensuring(rest));
                    return resource;
                });

            IO<ProjectionCoordinator> Started(IDocumentStore events)
                => from coordinator in Own(() => new ProjectionCoordinator(events, address.Loggers.Match(
                       Some: static factory => factory.CreateLogger<ProjectionCoordinator>(),
                       None: static () => NullLogger<ProjectionCoordinator>.Instance)))
                   from started in IO.liftAsync(env => coordinator.StartAsync(env.Token).ToUnit())
                   select coordinator;

            IO<NpgsqlDataSource> Connect(PostgresSource source, SqlAccess access)
                => source switch {
                    NpgsqlDataSource borrowed => IO.pure(borrowed),
                    string connection => Own(() => address.DataSource(connection, access)),
                };

            return from direct in Connect(address.Connections.Direct, SqlAccess.Direct)
                   from pooled in address.Connections.Pooled.Traverse(source => Connect(source, SqlAccess.Write)).As()
                   from read in address.Connections.Read.Traverse(source => Connect(source, SqlAccess.Read)).As()
                   let writer = pooled.IfNone(direct)
                   let reader = read.IfNone(writer)
                   let standby = reader is NpgsqlMultiHostDataSource || !ReferenceEquals(reader, writer)
                       ? Some(Targeted(reader, TargetSessionAttributes.Standby)) : Option<NpgsqlDataSource>.None
                   let primary = Targeted(direct, TargetSessionAttributes.Primary)
                   let dialect = new SqlDialect(Provider, PostgresInterpreter.MapFault) { DatabaseSchema = address.DatabaseSchema, EmitNotices = true }
                   let schema = SqlInterpreter.Owned(address.Schema.IfNone(StoreSchema.Empty), dialect)
                   let mapping = new MappingSchema(schema.Mapping, s_scalars, Provider.MappingSchema)
                   from supported in when(address.Coordinator.IsSome, Opened(primary).Using(static connection => VerifyDirect(connection, primary: true)))
                   let options = new StoreOptions()
                   let clock = new ScopedTimeProvider(address.Clock.IfNone(options.Events.TimeProvider))
                   from eventStore in Own(() => new DocumentStore(Configure(options, address, primary, clock)))
                   from notices in Own(() => new PostgresListener(primary, Channel(address), now))
                   from daemon in address.Coordinator.Traverse(_ => Started(eventStore)).As()
                   select new PostgresSources(address, schema, mapping, new DataOptions().UseMappingSchema(mapping), dialect, primary,
                       Targeted(writer, TargetSessionAttributes.Primary), Targeted(reader, TargetSessionAttributes.PreferStandby),
                       standby, eventStore, clock, daemon, notices, release.Value);
        }, static (release, result) => when(result.IsFail, release.Value));

    public ValueTask DisposeAsync() => new(close.RunAsync(CancellationToken.None).AsTask());

    internal static IO<NpgsqlConnection> Opened(NpgsqlDataSource source)
        => IO.liftVAsync(env => source.OpenConnectionAsync(env.Token)).Transferring(connection =>
            IO.lift(PostgresAddress.ValidateServerVersion(connection.PostgreSqlVersion)).Map(_ => connection));

    internal static IO<Unit> VerifyDirect(NpgsqlConnection connection, bool primary = false)
        => IO.lift(() => new NpgsqlCommand("SELECT pg_backend_pid(), pg_is_in_recovery()", connection)).Using(command =>
            IO.liftAsync(env => command.ExecuteReaderAsync(env.Token)).Using(reader =>
                from hasRow in IO.liftAsync(env => reader.ReadAsync(env.Token))
                from present in guard<Error>(hasRow, static () => Fault.Of(StorageReason.Unavailable, typeof(NpgsqlConnection)))
                let backend = reader.GetInt32(0)
                let inRecovery = reader.GetBoolean(1)
                from direct in guard<Error>(backend == connection.ProcessID, () => Fault.Of(StorageReason.Unsupported, (Backend: backend, Client: connection.ProcessID)))
                from available in guard<Error>(!primary || !inRecovery, () => Fault.Of(StorageReason.Unavailable, (Expected: TargetSessionAttributes.Primary, InRecovery: inRecovery)))
                select unit));

    internal IO<Unit> Reloaded()
        => Seq(Direct, pooled, read).Distinct().IterM(static source => IO.liftAsync(env => source.ReloadTypesAsync(env.Token).ToUnit()));

    private static NpgsqlDataSource Targeted(NpgsqlDataSource source, TargetSessionAttributes session) => source is NpgsqlMultiHostDataSource hosts ? hosts.WithTargetSession(session) : source;

    private static StoreOptions Configure(StoreOptions options, PostgresAddress address, NpgsqlDataSource direct, ScopedTimeProvider clock) {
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
        options.Events.TimeProvider = clock;
        options.Events.UseListenNotifyForEventAppends = address.Coordinator.IsSome;
        options.Events.AddEventTypes(address.EventTypes);
        _ = options.Events.RegisterTagType<TextTag, string>(static tag => tag.Value, TextTag.Suffix);
        _ = address.EventTagTypes.Iter(register => register(options.Events));
        _ = address.Projections.Iter(row => options.Projections.Add(row.Projection, row.Lifecycle));
        _ = address.Daemon.Iter(mode => options.Projections.AsyncMode = mode);
        return options;
    }

    // --- [MAPPING]

    internal static string Quote(string name) => SchemaUtils.QuoteName(name, SchemaUtils.IdentifierUsage.General);

    internal static PostgresqlObjectName Named(EntityDescriptor entity) => new(entity.SchemaName ?? "public", entity.TableName, SchemaUtils.IdentifierUsage.General);

    internal static string Qualified(EntityDescriptor entity, string index) => $"{Quote(Named(entity).Schema)}.{Quote(index)}";

    internal static string Channel(PostgresAddress address) => Bounded($"{address.DatabaseSchema}.notices");

    internal static string Owner(PostgresAddress address)
        => $"left(encode(sha256(convert_to(json_build_array(current_database(), {SqlCheck.Literal(address.DatabaseSchema)})::text, 'UTF8')), 'hex'), {sizeof(ulong) * 2}) || '_'";

    internal static string Slot(PostgresAddress address, string subscriber) {
        string suffix = subscriber is [not '_', ..] && subscriber.Length <= MaxIdentifierBytes - sizeof(ulong) * 2 - 1 && !subscriber.AsSpan().ContainsAnyExcept(s_slot)
            ? subscriber
            : $"_{Fingerprint(subscriber)}";
        return $"{Owner(address)} || {SqlCheck.Literal(suffix)}";
    }

    internal static string Bounded(string name) => Encoding.UTF8.GetByteCount(name) switch { <= MaxIdentifierBytes => name, _ => Fingerprint(name) };

    internal static string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(static column => Quote(column.ColumnName)));

    private static string Fingerprint(string value) => Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(value)));
}
