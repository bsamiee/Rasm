using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Threading.Channels;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Documents;
using StackExchange.Redis;
using StackExchange.Redis.KeyspaceIsolation;

namespace Rasm.Data.Server.Caching;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode;
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress {
    internal Option<StackExchangeRedisInstrumentation> Instrumentation { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(Configuration))
            .Bind(connection => (
                    from policies in toSeq(connection.GetServers())
                        .Filter(static server => !server.IsReplica)
                        .Traverse(static server => IO.liftAsync(() => server.ConfigGetAsync("maxmemory-policy")).Map(static found => toSeq(found).Head.Map(static pair => pair.Value))
                            | @catch(
                                static error => error.Exception.Exists(static thrown =>
                                    thrown is RedisServerException { Kind: RedisErrorKind.NoPermission or RedisErrorKind.UnknownCommand }),
                                static _ => IO.pure(Option<string>.None)))
                        .As()
                    from accepted in IO.lift(Fault.Unless(
                        policies.Somes().ForAll(policy => (Mode, policy is "noeviction") is (ValkeyMode.Cache, false) or (ValkeyMode.DurableKeyValue, true)),
                        DataReason.Invalid,
                        (Mode, Policies: policies.Somes())))
                    from traced in IO.lift(() => Instrumentation.Map(held => held.AddConnection(connection)))
                    select (StoreInterpreter)new ValkeyInterpreter(now, this, connection, traced, None))
                .IfFail(error => IO.liftVAsync(() => connection.DisposeAsync().ToUnit()).Bind(_ => IO.fail<StoreInterpreter>(error))))
            .MapFail(ValkeyInterpreter.Faulted);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ValkeyInterpreter(IO<Instant> now, ValkeyAddress address, IConnectionMultiplexer connection, Option<IDisposable> traced, Option<IBatch> batch)
    : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    private readonly IDatabase _direct = connection.GetDatabase().WithKeyPrefix(address.KeyPrefix);

    private IDatabaseAsync Database => batch.Match(Some: static held => (IDatabaseAsync)held, None: () => _direct);

    public override ValueTask DisposeAsync()
        => new(IO.lift(() => traced.Iter(static held => held.Dispose()))
            .Bind(_ => IO.liftVAsync(() => connection.DisposeAsync().ToUnit()))
            .Bind(_ => IO.liftVAsync(() => base.DisposeAsync().ToUnit()))
            .RunAsync()
            .AsTask());

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => (scope, address.Mode) switch {
            (Scope.Batch, _) or (Scope.WriteTransaction, ValkeyMode.DurableKeyValue) => unit,
            (Scope.ReadTransaction, _) or (Scope.WriteTransaction, ValkeyMode.Cache) => base.Accepts(scope),
        };

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => (scope switch {
            Scope.Batch => IO.lift(() => _direct.CreateBatch()).Map(static opened => (Batch: opened, Flush: IO.lift(opened.Execute))),
            Scope.WriteTransaction => IO.lift(() => _direct.CreateTransaction()).Map(opened => (Batch: (IBatch)opened, Flush: IO
                .liftAsync(() => opened.ExecuteAsync())
                .MapFail(Faulted)
                .Bind(committed => IO.lift(Fault.Unless(committed, DataReason.PreconditionFailed, (Engine: GetType(), Scope: scope)))))),
            Scope.ReadTransaction => IO.fail<(IBatch Batch, IO<Unit> Flush)>(Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope))),
        })
            .Bind(opened => from read in IO.lift(() => plan(new ValkeyInterpreter(Now, address, connection, traced, Some(opened.Batch)))).Flatten()
                            from flushed in opened.Flush
                            from value in read
                            select value);

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key)
        => Serving<ValkeyMode.DurableKeyValue>().Bind(_ => Staged(
            IO.lift(() => Database.StringGetAsync(Key(Values, keyspace, key))),
            static reading => IO.liftAsync(() => reading).Bind(static value => IO.lift(Optional((byte[]?)value).Traverse(static bytes => Unsealed(bytes)).As()))));

    protected override Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (Serving<ValkeyMode.DurableKeyValue>(), Refused(when, static held => held switch {
            Precondition.Absent or Precondition.Exists => None,
            Precondition.Matching or Precondition.AtVersion => Some(DataReason.Unsupported),
        }))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Written(
                Key(Values, keyspace, key),
                keyspace,
                key,
                ChangeKind.Upserted,
                when,
                (stored, current) => Set(stored, Sealed(value, []), Expiry(expiry), when, current).Map(static wrote => (unit, wrote)),
                static (_, _) => unit));

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => (Serving<ValkeyMode.DurableKeyValue>(), Refused(when, static held => held switch {
            Precondition.Exists => None,
            Precondition.Absent => Some(DataReason.Invalid),
            Precondition.Matching or Precondition.AtVersion => Some(DataReason.Unsupported),
        }))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Written(
                Key(Values, keyspace, key),
                keyspace,
                key,
                ChangeKind.Deleted,
                when,
                (stored, current) => Deleted(stored, when, current).Map(static wrote => (unit, wrote)),
                static (_, wrote) => wrote));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Serving<ValkeyMode.DurableKeyValue>().Bind(_ => Staged(Scanned(Values, keyspace, prefix, limit), static keys => IO.pure(keys)));

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Serving<ValkeyMode.DurableKeyValue>().Bind(_ => Staged(
            IO.lift(() => Database.StringGetAsync(Key(Documents, collection, key))),
            reading => IO.liftAsync(() => reading).Bind(value => IO.lift(Optional((byte[]?)value).Traverse(bytes => Opened(key, bytes)).As()))));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => (Serving<ValkeyMode.DurableKeyValue>(), Refused(when, held => held switch {
            Precondition.AtVersion => Some(DataReason.Unsupported),
            Precondition.Matching when Database is IBatch and not ITransaction => Some(DataReason.Unsupported),
            Precondition.Absent or Precondition.Exists or Precondition.Matching => None,
        }))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Written(
                Key(Documents, collection, key),
                collection,
                key,
                ChangeKind.Upserted,
                when,
                (stored, current) => from at in Now
                                     let envelope = Sealed(content, [.. Little(version.IfNone(-1)), .. Little(at.ToUnixTimeTicks())])
                                     from wrote in Set(stored, envelope, Expiration.Default, when, current)
                                     select (envelope, wrote),
                static (envelope, _) => Digested(envelope)));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => (Serving<ValkeyMode.DurableKeyValue>(), Refused(when, held => held switch {
            Precondition.Absent => Some(DataReason.Invalid),
            Precondition.AtVersion => Some(DataReason.Unsupported),
            Precondition.Matching when Database is IBatch and not ITransaction => Some(DataReason.Unsupported),
            Precondition.Exists or Precondition.Matching => None,
        }))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Written(
                Key(Documents, collection, key),
                collection,
                key,
                ChangeKind.Deleted,
                when,
                (stored, current) => Deleted(stored, when, current).Map(static wrote => (unit, wrote)),
                static (_, wrote) => wrote));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Serving<ValkeyMode.DurableKeyValue>().Bind(_ => Staged(
            from keys in Scanned(Documents, collection, prefix, limit)
            from found in keys.Traverse(key => IO.liftAsync(() => _direct.StringGetAsync(Key(Documents, collection, key)))
                    .Map(value => Optional((byte[]?)value).Map(bytes => (Key: key, Bytes: bytes))))
                .As()
            from stored in IO.lift(found.Somes().Traverse(static held => Opened(held.Key, held.Bytes)).As())
            select stored.Map(static held => new Stored<Unit>(held.Key, unit, held.Revision, held.UpdatedAt, held.ByteCount, held.SchemaVersion)),
            static listed => IO.pure(listed)));

    // --- [CACHE]

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => address.Mode switch {
            ValkeyMode.Cache { DefaultPolicy: var fallback } => Fault
                .Unless(
                    policy.ForAll(static held => held is { FailSafeMax.IsNone: true, SoftTimeout.IsNone: true }),
                    DataReason.Unsupported,
                    (Engine: GetType(), Region: region, Policy: policy))
                .Bind(_ => Staged(
                    from held in IO.liftAsync(() => Database.StringGetAsync(Key(Entries, region, key)))
                    from cached in IO.lift(Optional((byte[]?)held).Traverse(bytes => Unsealed(bytes).Bind(codec.Decode)).As())
                    let duration = policy.Bind(static stated => stated.Duration) || fallback.Bind(static stated => stated.Duration)
                    from value in cached.Match(Some: IO.pure, None: factory)
                    from added in when(cached.IsNone, IO
                            .lift(() => codec.Encode(value))
                            .Bind(encoded => IO.liftAsync(() => Database.StringSetAsync(Key(Entries, region, key), Sealed(encoded, []), Expiry(duration), ValueCondition.NotExists)))
                            .Map(static _ => unit))
                        .As()
                    from tagged in when(cached.IsNone, policy
                            .ToSeq()
                            .Bind(static stated => stated.Tags)
                            .Traverse(tag => Tagged(Key(Tags, region, tag), Key(Entries, region, key), duration))
                            .As()
                            .Map(static _ => unit))
                        .As()
                    select value,
                    static value => IO.pure(value))),
            ValkeyMode.DurableKeyValue => Fault.Of(DataReason.Unsupported, (Engine: GetType(), address.Mode)),
        };

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => Serving<ValkeyMode.Cache>().Bind(_ => Staged(
            IO.lift(() => Database.KeyDeleteAsync(Key(Entries, region, key))),
            static deleting => IO.liftAsync(() => deleting).Map(static _ => unit)));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => Serving<ValkeyMode.Cache>().Bind(_ => Staged(
            IO.liftAsync(() => _direct.SetMembersAsync(Key(Tags, region, tag)))
                .Map(members => toSeq(members).Map(member => Database.KeyDeleteAsync((string)member!)).Add(Database.KeyDeleteAsync(Key(Tags, region, tag)))),
            static deleting => IO.liftAsync(() => Task.WhenAll(deleting)).Map(static _ => unit)));

    private IO<Unit> Tagged(RedisKey tag, RedisValue member, Option<NodaTime.Duration> duration)
        => IO.lift(() => _direct.CreateTransaction())
            .Bind(fresh => IO.liftAsync(() => ignore((
                    fresh.AddCondition(Condition.KeyNotExists(tag)),
                    fresh.SetAddAsync(tag, member),
                    duration.Map(span => fresh.KeyExpireAsync(tag, span.ToTimeSpan()))))
                .Return(() => fresh.ExecuteAsync())))
            .Bind(created => when(!created, IO
                    .liftAsync(() => Database.SetAddAsync(tag, member))
                    .Bind(_ => IO.liftAsync(() => duration.Match(
                        Some: span => Database.KeyExpireAsync(tag, span.ToTimeSpan(), ExpireWhen.GreaterThanCurrentExpiry),
                        None: () => Database.KeyPersistAsync(tag))))
                    .Map(static _ => unit))
                .As());

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => IO.pure(IO.pure(Source.lift(NoticesAsync(channel)).Filter(notice => NoticePayload.Passes(notice, prefix))));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Staged(
            IO.lift(() => Database.PublishAsync(RedisChannel.Literal(channel), message)),
            static publishing => IO.liftAsync(() => publishing).Map(static count => Some(count)));

    private async IAsyncEnumerable<ChangeNotice> NoticesAsync(string channel, [EnumeratorCancellation] CancellationToken token = default) {
        Channel<ChangeNotice> notices = Channel.CreateUnbounded<ChangeNotice>(new UnboundedChannelOptions { SingleReader = true });
        EventHandler<ConnectionFailedEventArgs> restored = (_, _) => notices.Writer.TryWrite(new ChangeNotice(channel, "", ChangeKind.Invalidated, None, Now.Run()));
        ChannelMessageQueue messages = await connection.GetSubscriber().SubscribeAsync(RedisChannel.Literal(address.KeyPrefix + channel)).ConfigureAwait(false);
        messages.OnMessage(message => notices.Writer.TryWrite(NoticePayload.Decoded(channel, (string?)message.Message ?? "", Now.Run())));
        connection.ConnectionRestored += restored;
        try {
            await foreach (ChangeNotice notice in notices.Reader.ReadAllAsync(token).ConfigureAwait(false)) {
                yield return notice;
            }
        } finally {
            connection.ConnectionRestored -= restored;
            await messages.UnsubscribeAsync().ConfigureAwait(false);
        }
    }

    // --- [WRITES]

    private Fin<Unit> Serving<TMode>() where TMode : ValkeyMode => Fault.Unless(address.Mode is TMode, DataReason.Unsupported, (Engine: GetType(), address.Mode));

    private Fin<Unit> Refused(Option<Precondition> when, Func<Precondition, Option<DataReason>> refusal)
        => when.Bind(refusal).Match(Some: Fin<Unit> (reason) => Fault.Of(reason, (Engine: GetType(), When: when)), None: static () => unit);

    private Fin<IO<IO<TResult>>> Written<TPrepared, TResult>(RedisKey stored, string channel, string key, ChangeKind kind, Option<Precondition> when,
        Func<RedisKey, RedisValue, IO<(TPrepared Prepared, Task<bool> Wrote)>> write, Func<TPrepared, bool, TResult> answer)
        => Staged(
            when.Bind(static held => held is Precondition.Matching { Revision: var revision } ? Some(revision) : None)
                .Match(
                    None: static () => IO.pure(RedisValue.Null),
                    Some: revision => IO.liftAsync(() => _direct.StringGetAsync(stored)).Bind(current => IO.lift(Optional((byte[]?)current)
                        .ToFin(Fault.Of(DataReason.NotFound, stored))
                        .Bind(bytes => Fault.Unless(Digested(bytes) == revision, DataReason.Conflict, stored))
                        .Map(_ => current))))
                .Bind(current => write(stored, current))
                .Map(staged => (staged.Prepared, staged.Wrote, Queued: Optional(Database as ITransaction).Map(multi => Noticed(multi, channel, key, kind)))),
            staged => from wrote in IO.liftAsync(() => staged.Wrote)
                      from held in IO.lift(when.Filter(_ => !wrote).Match(
                          Some: Fin<bool> (stated) => Fault.Of(
                              stated switch {
                                  Precondition.Absent => DataReason.Taken,
                                  Precondition.Exists => DataReason.NotFound,
                                  Precondition.Matching or Precondition.AtVersion => DataReason.Conflict,
                              },
                              stored),
                          None: () => wrote))
                      from noticed in when(held && staged.Queued.IsNone, IO.liftAsync(() => Noticed(_direct, channel, key, kind)).Map(static _ => unit)).As()
                      select answer(staged.Prepared, held));

    private static Task<long> Noticed(IDatabaseAsync through, string channel, string key, ChangeKind kind)
        => through.PublishAsync(RedisChannel.Literal(channel), NoticePayload.Encoded(key, kind));

    private IO<Task<bool>> Set(RedisKey stored, RedisValue value, Expiration expiry, Option<Precondition> when, RedisValue current)
        => IO.lift(() => Database.StringSetAsync(stored, value, expiry, Conditioned(stored, when, current)));

    private IO<Task<bool>> Deleted(RedisKey stored, Option<Precondition> when, RedisValue current)
        => (Database, current.IsNull) switch {
            (ITransaction multi, _) => IO.lift(() => ignore(Conditioned(stored, when, current)).Return(() => multi.KeyDeleteAsync(stored))),
            (_, true) => IO.lift(() => Database.KeyDeleteAsync(stored)),
            (_, false) => IO.lift(() => _direct.CreateTransaction()).Map(own => ignore((own.AddCondition(Condition.StringEqual(stored, current)), own.KeyDeleteAsync(stored)))
                .Return(() => own.ExecuteAsync())),
        };

    private ValueCondition Conditioned(RedisKey stored, Option<Precondition> when, RedisValue current)
        => when
            .Map(held => held switch {
                Precondition.Absent => (Multi: Condition.KeyNotExists(stored), Single: ValueCondition.NotExists),
                Precondition.Exists => (Multi: Condition.KeyExists(stored), Single: ValueCondition.Exists),
                Precondition.Matching or Precondition.AtVersion => (Multi: Condition.StringEqual(stored, current), Single: ValueCondition.Equal(current)),
            })
            .Match(
                Some: guard => Database switch {
                    ITransaction multi => ignore(multi.AddCondition(guard.Multi)).Return(ValueCondition.Always),
                    _ => guard.Single,
                },
                None: static () => ValueCondition.Always);

    private static Expiration Expiry(Option<NodaTime.Duration> span) => span.Map(static held => new Expiration(held.ToTimeSpan())).IfNone(Expiration.Default);

    private static Fin<IO<IO<TResult>>> Staged<TStaged, TResult>(IO<TStaged> stage, Func<TStaged, IO<TResult>> read)
        => stage.MapFail(Faulted).Map(staged => read(staged).MapFail(Faulted));

    // --- [KEYS]

    private const string Values = "kv";
    private const string Documents = "doc";
    private const string Entries = "cache";
    private const string Tags = "tag";

    [GeneratedRegex(@"[*?\[\]\\]")]
    private static partial Regex Glob { get; }

    private static string Key(string family, string space, string key) => $"{family}:{space}:{key}";

    private IO<Seq<string>> Scanned(string family, string space, Option<string> prefix, Option<int> limit)
        => toSeq(connection.GetServers())
            .Filter(static server => !server.IsReplica)
            .Traverse(server => IO.liftVAsync(env => server
                .KeysAsync(pattern: $"{Glob.Replace(address.KeyPrefix + Key(family, space, prefix.IfNone("")), @"\$0")}*")
                .ToArrayAsync(env.Token)))
            .As()
            .Map(found => limit.Fold(
                toSeq(found
                    .Bind(static keys => toSeq(keys))
                    .Map(held => ((string)held!)[(address.KeyPrefix + Key(family, space, "")).Length..])
                    .Distinct()
                    .OrderBy(static held => held, StringComparer.Ordinal)),
                static (keys, count) => keys.Take(count)));

    // --- [ENVELOPES]

    private const int Header = sizeof(byte) + sizeof(int) + sizeof(long);

    private static byte[] Little<T>(T value) where T : IBinaryInteger<T>
        => new byte[value.GetByteCount()] is var bytes && value.TryWriteLittleEndian(bytes, out _) ? bytes : [];

    private static byte[] Sealed(EncodedBytes content, ReadOnlySpan<byte> stamp)
        => [(byte)CodecKind.Items.Index().First(entry => entry.Item == content.Kind).Index, .. stamp, .. content.Bytes.Span];

    private static Fin<EncodedBytes> Unsealed(ReadOnlyMemory<byte> envelope)
        => (envelope.IsEmpty ? None : toSeq(CodecKind.Items).At(envelope.Span[0]))
            .Map(kind => new EncodedBytes(kind, envelope[sizeof(byte)..]))
            .ToFin(Fault.Of(DataReason.Corrupt, (Envelope: typeof(EncodedBytes), envelope.Length)));

    private static Fin<Stored<EncodedBytes>> Opened(string key, ReadOnlyMemory<byte> envelope)
        => (envelope.Length >= Header ? toSeq(CodecKind.Items).At(envelope.Span[0]) : None)
            .Map(kind => new Stored<EncodedBytes>(
                key,
                new EncodedBytes(kind, envelope[Header..]),
                Digested(envelope.Span),
                Instant.FromUnixTimeTicks(BinaryPrimitives.ReadInt64LittleEndian(envelope.Span[(sizeof(byte) + sizeof(int))..])),
                envelope.Length - Header,
                Some(BinaryPrimitives.ReadInt32LittleEndian(envelope.Span[sizeof(byte)..])).Filter(static version => version >= 0)))
            .ToFin(Fault.Of(DataReason.Corrupt, (Key: key, envelope.Length)));

    private static Revision Digested(ReadOnlySpan<byte> envelope) => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, envelope));

    // --- [FAULTS]

    private static readonly HashMap<RedisErrorKind, DataReason> s_reasons = HashMap(
        (RedisErrorKind.ConnectionFault, DataReason.Unavailable), (RedisErrorKind.Timeout, DataReason.Unavailable), (RedisErrorKind.Loading, DataReason.Unavailable),
        (RedisErrorKind.ReadOnly, DataReason.Unavailable), (RedisErrorKind.ClusterDown, DataReason.Unavailable), (RedisErrorKind.MasterDown, DataReason.Unavailable),
        (RedisErrorKind.TryAgain, DataReason.Unavailable), (RedisErrorKind.NoReplicas, DataReason.Unavailable), (RedisErrorKind.Misconfigured, DataReason.Unavailable),
        (RedisErrorKind.NoPermission, DataReason.AccessDenied), (RedisErrorKind.NoAuth, DataReason.AccessDenied), (RedisErrorKind.WrongPass, DataReason.AccessDenied),
        (RedisErrorKind.NotPermitted, DataReason.AccessDenied),
        (RedisErrorKind.OutOfMemory, DataReason.Throttled), (RedisErrorKind.Busy, DataReason.Throttled), (RedisErrorKind.MaxClients, DataReason.Throttled));

    internal static Error Faulted(Error error)
        => error.Exception
            .Bind(static thrown => thrown switch {
                RedisConnectionException or RedisTimeoutException => Some(DataReason.Unavailable),
                RedisServerException { Kind: var kind } => Some(s_reasons.Find(kind).IfNone(DataReason.Invalid)),
                RedisCommandException => Some(DataReason.Invalid),
                _ => Option<DataReason>.None,
            })
            .Map(Error (reason) => Fault.Of(reason, typeof(ValkeyAddress), inner: error))
            .IfNone(error);
}
