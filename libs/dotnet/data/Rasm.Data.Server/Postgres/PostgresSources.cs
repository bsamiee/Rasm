using System.Collections.Generic;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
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

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PostgresRole {
    Direct,
    Pooled,
    Read,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CellRow<TRead>(string Scope, string Key, long Revision, int? SchemaVersion, CodecKind Codec, string? Json, byte[]? Bytes, Instant UpdatedAt,
    Instant? ExpiresAt);

internal sealed record WorkHolder(Guid Token, WorkerId Worker);

internal sealed record WorkRow(WorkId Id, string Queue, string Partition, WorkStatus Status, int Priority, byte[] Data, CodecKind DataCodec, int MaxAttempts, Instant VisibleAt,
    string? DedupeKey, int Attempts = 0, long Fence = 0, WorkHolder? Holder = null, Instant? HeartbeatAt = null, byte[]? Checkpoint = null, CodecKind? CheckpointCodec = null,
    bool CancelRequested = false, string? Detail = null) {
    internal Option<EncodedBytes> Resume => (Checkpoint, CheckpointCodec) is ( { } bytes, { } codec) ? new EncodedBytes(codec, bytes) : None;
}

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
    private readonly Lazy<Task> _listening;

    internal PostgresListener(NpgsqlDataSource direct, Seq<string> channels, IO<Instant> now) {
        Invalidated = now.Map(static at => NoticePayload.Decoded("", "", at));
        _listening = new Lazy<Task>(() => Listening(direct, channels, now).RunAsync(_stop.Token).AsTask());
    }

    private event Action<ChangeNotice> Noticed = static _ => { };

    private IO<ChangeNotice> Invalidated { get; }

    public async ValueTask DisposeAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        await (_listening.IsValueCreated ? _listening.Value : Task.CompletedTask).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        _stop.Dispose();
    }

    internal static string Written(string scope, string body) => $"{JsonSerializer.Serialize(scope)}\n{body}";

    internal Source<ChangeNotice> Heard(string channel, Option<string> prefix)
        => MonadIO.liftIO<Source, IAsyncEnumerable<ChangeNotice>>(Received).As().Bind(static notices => Source.lift(notices))
            .Filter(notice => (notice.Channel.Length is 0 || notice.Channel == channel) && NoticePayload.Passes(notice, prefix))
            .Map(notice => notice with { Channel = channel });

    private IO<IAsyncEnumerable<ChangeNotice>> Received
        => from inbox in IO.lift(static () => Channel.CreateUnbounded<ChangeNotice>(new UnboundedChannelOptions { SingleReader = true }))
           let receive = new Action<ChangeNotice>(notice => inbox.Writer.TryWrite(notice))
           from subscribed in use(IO.lift(() => Noticed += receive), _ => IO.lift(() => Noticed -= receive))
           from listening in IO.lift(() => _listening.Value)
           from missed in Invalidated.Map(inbox.Writer.TryWrite)
           from token in IO.token
           select inbox.Reader.ReadAllAsync(token);

    private static ChangeNotice Read(string payload, Instant at)
        => payload.Split('\n', 2) is [var scope, var body] ? NoticePayload.Decoded(JsonSerializer.Deserialize<string>(scope) ?? "", body, at) : NoticePayload.Decoded("", "", at);

    private IO<Unit> Listening(NpgsqlDataSource direct, Seq<string> channels, IO<Instant> now)
        => (from connection in useAsync(IO.liftVAsync(env => direct.OpenConnectionAsync(env.Token)))
            from heard in IO.lift(() => connection.Notification += (_, notice) => Noticed(Read(notice.Payload, now.Run())))
            from listened in PostgresInterpreter.Executed(connection, string.Join(' ', channels.Map(static channel => $"LISTEN {PostgresSources.Quote(channel)};")))
            from missed in Invalidated.Bind(notice => IO.lift(() => Noticed(notice)))
            from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
            select unit)
            .Bracket()
            .RetryWhile(Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30)), static error => !error.Is(Errors.Cancelled));
}

internal sealed record PostgresSources(PostgresAddress Address, StoreSchema Schema, MappingSchema Mapping, NpgsqlDataSource Direct, NpgsqlDataSource Pooled, NpgsqlDataSource Read,
    IDocumentStore Events, Option<ProjectionCoordinator> Daemon, PostgresListener Notices, Seq<IAsyncDisposable> Owned) : IAsyncDisposable {
    internal static readonly IDataProvider Provider = PostgreSQLTools.GetDataProvider(PostgreSQLVersion.v19);
    private static readonly JsonSerializerOptions s_json = StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver());

    internal Atom<NpgsqlLogSequenceNumber> Written { get; } = Atom(default(NpgsqlLogSequenceNumber));

    internal bool Replicated => !ReferenceEquals(Read, Pooled);

    // --- [LIFECYCLE]

    internal static IO<PostgresSources> Open(PostgresAddress address, IO<Instant> now)
        => (from direct in Opened(address, PostgresRole.Direct, address.Connections.Direct)
            from pooled in address.Connections.Pooled.Traverse(source => Opened(address, PostgresRole.Pooled, source)).As()
            from read in address.Connections.Read.Traverse(source => Opened(address, PostgresRole.Read, source)).As()
            let writer = pooled.Map(static held => held.Source).IfNone(direct.Source)
            let schema = address.Schema.IfNone(StoreSchema.Empty)
                .Entity(Kept<CellRow<Stored<EncodedBytes>>>(address.DatabaseSchema, "documents", nameof(CellRow<>.Scope), nameof(CellRow<>.Key)))
                .Entity(Kept<CellRow<EncodedBytes>>(address.DatabaseSchema, "key_values", nameof(CellRow<>.Scope), nameof(CellRow<>.Key)))
                .Entity(Kept<WorkRow>(address.DatabaseSchema, "work", nameof(WorkRow.Queue), nameof(WorkRow.Id)))
            let mapping = new MappingSchema(schema.Mapping, Scalars())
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

    private static IO<(NpgsqlDataSource Source, Seq<IAsyncDisposable> Owned)> Opened(PostgresAddress address, PostgresRole role, PostgresSource source)
        => source switch {
            NpgsqlDataSource held => IO.pure((Source: held, Owned: Seq<IAsyncDisposable>())),
            string connection => useAsync(IO.lift(() => {
                NpgsqlDataSourceBuilder builder = new($"Application Name={address.DatabaseSchema} {role};{role switch {
                    PostgresRole.Direct => "Keepalive=30;Max Auto Prepare=64",
                    PostgresRole.Pooled => "No Reset On Close=true",
                    PostgresRole.Read => "Max Auto Prepare=64",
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

    internal static string Channel(EntityDescriptor entity) => Channeled($"{entity.SchemaName ?? "public"}.{entity.TableName}");

    internal static string Published(PostgresAddress address) => Channeled($"{address.DatabaseSchema}.published");

    internal static Fin<Seq<ColumnDescriptor>> Columns<T>(EntityDescriptor entity, Seq<ColumnRef<T>> columns) where T : class
        => columns.Traverse(column => Optional(entity[column.MemberName]).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Column: column.MemberName)))).As();

    private static string Channeled(string name)
        => Encoding.UTF8.GetBytes(name) switch { { Length: < 64 } => name, var bytes => Convert.ToHexStringLower(MD5.HashData(bytes)) };

    internal static Seq<ColumnDescriptor> Keys(EntityDescriptor entity)
        => toSeq(entity.Columns.Where(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder)).Strict();

    internal static string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(static column => Quote(column.ColumnName)));

    private static Action<EntityMappingBuilder<T>> Kept<T>(string schema, string table, params string[] keys)
        => map => ignore(toSeq(typeof(T).GetProperties()).Filter(static member => member.CanWrite).Fold(
            map.HasAttribute(new TableAttribute(table) { Schema = schema }),
            (held, member) => held.HasAttribute(member, new ColumnAttribute(JsonNamingPolicy.SnakeCaseLower.ConvertName(member.Name)) {
                IsPrimaryKey = keys.Contains(member.Name),
                PrimaryKeyOrder = Array.IndexOf(keys, member.Name),
                DataType = member.Name is nameof(CellRow<>.Json) ? DataType.BinaryJson : DataType.Undefined,
            })));

    private static MappingSchema Scalars() {
        MappingSchema mapping = new();
        _ = Seq(
                (Type: typeof(string), Data: DataType.Text),
                (Type: typeof(Instant), Data: DataType.DateTimeOffset),
                (Type: typeof(WorkHolder), Data: DataType.BinaryJson),
                (Type: typeof(NpgsqlTid), Data: DataType.Undefined),
                (Type: typeof(Vector), Data: DataType.Undefined),
                (Type: typeof(HalfVector), Data: DataType.Undefined),
                (Type: typeof(SparseVector), Data: DataType.Undefined))
            .Iter(row => mapping.AddScalarType(row.Type, row.Data));
        return mapping
            .SetConverter<WorkHolder, DataParameter>(static holder => new DataParameter(null, JsonSerializer.Serialize(holder, s_json), DataType.BinaryJson))
            .SetConverter<string, WorkHolder>(static text => JsonSerializer.Deserialize<WorkHolder>(text, s_json)!);
    }

    // --- [UPSERTS]

    internal static Seq<object?> Keyed<T>(Seq<ColumnDescriptor> keys, T row) where T : class => keys.Map(key => key.GetProviderValue(row)).Strict();

    internal static string Overwriting(Seq<ColumnDescriptor> columns)
        => $"DO UPDATE SET {string.Join(", ", columns.Map(static column => Quote(column.ColumnName)).Map(static name => $"{name} = EXCLUDED.{name}"))}";

    internal static Seq<(string Sql, DataParameter[] Cells)> Upserts<T>(EntityDescriptor entity, Seq<T> rows, Seq<ColumnDescriptor> keys,
        Func<Seq<ColumnDescriptor>, string> action) where T : class {
        Seq<ColumnDescriptor> columns = toSeq(entity.Columns).Filter(static column => !column.SkipOnInsert).Strict();
        Seq<ColumnDescriptor> settable = columns.Filter(column => !column.SkipOnUpdate && !keys.Exists(key => ReferenceEquals(key, column))).Strict();
        (string into, string on) = (Listed(columns), Listed(keys));
        return toSeq(rows.Rev().DistinctBy(row => Keyed(keys, row)).Reverse().Chunk(ushort.MaxValue / columns.Count)).Map(chunk => (
            $"""
            INSERT INTO {Named(entity)} AS stored ({into}) VALUES {string.Join(", ", Enumerable
                .Range(0, chunk.Length * columns.Count)
                .Select(static cell => string.Create(CultureInfo.InvariantCulture, $"@p{cell}"))
                .Chunk(columns.Count)
                .Select(static cells => $"({string.Join(", ", cells)})"))}
            ON CONFLICT ({on}) {action(settable.IsEmpty ? keys : settable)}
            """,
            (DataParameter[])[.. chunk
                .SelectMany(row => columns.Map(column => (Value: column.GetProviderValue(row), Type: column.GetDbDataType(true))))
                .Select(static (cell, at) => new DataParameter(string.Create(CultureInfo.InvariantCulture, $"p{at}"), cell.Value, cell.Type))]));
    }
}
