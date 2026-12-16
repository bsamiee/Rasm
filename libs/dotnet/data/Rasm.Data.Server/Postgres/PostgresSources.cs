using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using JasperFx;
using JasperFx.Events.Daemon;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Mapping;
using Marten;
using Marten.Events.Daemon.Coordination;
using Microsoft.Extensions.Logging.Abstractions;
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

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextTag(string Value) {
    internal const string Suffix = "text_tag";
    internal const char Separator = '\u001F';

    internal Option<(string Kind, string Value)> Pair => Value.Split(Separator, 2) is [var kind, var value] ? Some((kind, value)) : None;

    internal static TextTag Of((string Kind, string Value) tag) => new($"{tag.Kind}{Separator}{tag.Value}");
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoreTimeProvider(IO<Instant> now) : TimeProvider {
    public override DateTimeOffset GetUtcNow() => now.Run().ToDateTimeOffset();
}

file sealed class DescriptorReader(MappingSchema mapping) : EntityReader<EntityDescriptor> {
    public override EntityDescriptor Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) => mapping.GetEntityDescriptor(typeof(T));
}

internal sealed class PostgresListener : IAsyncDisposable {
    private readonly CancellationTokenSource _stop = new();
    private readonly Action<ChangeNotice> _raise = static _ => { };
    private readonly Event<ChangeNotice> _notices;
    private readonly IO<ChangeNotice> _missed;
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Unit> _listening;

    internal PostgresListener(NpgsqlDataSource direct, Seq<string> channels, IO<Instant> now) {
        _notices = new Event<ChangeNotice>(ref _raise);
        _missed = now.Map(static at => NoticePayload.Decoded("", "", at));
        _listening = new Microsoft.VisualStudio.Threading.AsyncLazy<Unit>(
            () => (from connection in useAsync(IO.liftVAsync(env => direct.OpenConnectionAsync(env.Token)))
                   from heard in IO.lift(() => connection.Notification += (_, notice) => _raise(Read(notice.Payload, now.Run())))
                   from command in useAsync(IO.lift(() => new NpgsqlCommand(string.Join(' ', channels.Map(static channel => $"LISTEN {PostgresSources.Quote(channel)};")), connection)))
                   from listened in IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token))
                   from missed in _missed.Bind(notice => IO.lift(() => _raise(notice)))
                   from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
                   select unit)
                .Bracket()
                .RetryWhile(Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30)), static error => !error.Is(Errors.Cancelled))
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

    private static ChangeNotice Read(string payload, Instant at)
        => payload.Split('\n', 2) is [var scope, var body] && JsonSerializer.Deserialize<string>(scope) is { } channel
            ? NoticePayload.Decoded(channel, body, at)
            : NoticePayload.Decoded("", "", at);
}

internal sealed record PostgresSources(PostgresAddress Address, StoreSchema Schema, MappingSchema Mapping, NpgsqlDataSource Direct, NpgsqlDataSource Pooled, NpgsqlDataSource Read,
    IDocumentStore Events, Option<ProjectionCoordinator> Daemon, PostgresListener Notices, Seq<IAsyncDisposable> Owned) : IAsyncDisposable {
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
            from notices in useAsync(IO.lift(() => new PostgresListener(
                direct.Source,
                Published(address).Cons(schema.Entities(new DescriptorReader(mapping)).Map(Channel)),
                now)))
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

    internal static string Channel(EntityDescriptor entity) => Bounded($"{entity.SchemaName ?? "public"}.{entity.TableName}");

    internal static string Published(PostgresAddress address) => Bounded($"{address.DatabaseSchema}.published");

    internal static Fin<Seq<ColumnDescriptor>> Columns<T>(EntityDescriptor entity, Seq<ColumnRef<T>> columns) where T : class
        => columns.Traverse(column => Optional(entity[column.MemberName]).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Column: column.MemberName)))).As();

    internal static string Bounded(string name) => Encoding.UTF8.GetByteCount(name) < 64 ? name : Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(name)));

    internal static Seq<ColumnDescriptor> Keys(EntityDescriptor entity)
        => toSeq(entity.Columns.Where(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder)).Strict();

    internal static string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(static column => Quote(column.ColumnName)));

    private static MappingSchema Scalars() {
        MappingSchema mapping = new();
        _ = Seq(
                new DbDataType(typeof(string), DataType.Text),
                new DbDataType(typeof(Instant), DataType.DateTimeOffset),
                new DbDataType(typeof(OffsetDateTime), DataType.DateTimeOffset),
                new DbDataType(typeof(LocalDateTime), DataType.DateTime2),
                new DbDataType(typeof(LocalDate), DataType.Date),
                new DbDataType(typeof(LocalTime), DataType.Time),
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
            .SetConverter<ReadOnlyMemory<float>, DataParameter>(static embedding => new DataParameter(name: null, new Vector(embedding), DataType.Undefined))
            .SetConverter<Vector, ReadOnlyMemory<float>>(static embedding => embedding.Memory);
    }
}
