using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Nerdbank.MessagePack;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Server.TieredCache;
using StackExchange.Redis;
using StackExchange.Redis.Availability;
using StackExchange.Redis.KeyspaceIsolation;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Data.Server.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode {
        public int PageSize { get; init; } = 256;
    }
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress {
    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => (from valid in IO.lift(Fault.Unless(Mode is not ValkeyMode.DurableKeyValue { PageSize: < 1 }, DataReason.Invalid, Mode))
            from connection in useAsync(ValkeyConnection.Open(Configuration, static parsed => parsed.AllowAdmin = true, Telemetry, KeyPrefix))
            from policies in toSeq(connection.Multiplexer.GetServers())
                .Filter(static server => server is { IsConnected: true, IsReplica: false })
                .Traverse(Eviction)
                .As()
            let observed = policies.Somes()
            from accepted in IO.lift(Fault.Unless(
                observed.ForAll(policy => policy.Evicts == (Mode is ValkeyMode.Cache)),
                DataReason.Invalid,
                (Mode, Policies: observed)))
            from interpreter in Mode switch {
                ValkeyMode.Cache mode => IO.lift(CacheTiers.Create(
                        new TieredCacheAddress(nameof(ValkeyMode.Cache), (Configuration, KeyPrefix), Configuration, mode.DefaultPolicy) { Telemetry = Telemetry },
                        connection)
                    .Map<StoreInterpreter>(tiered => new TieredCacheInterpreter(now, tiered, Some<Func<ValueTask>>(tiered.DisposeAsync)))),
                ValkeyMode.DurableKeyValue durable => IO.pure<StoreInterpreter>(
                    new ValkeyInterpreter(now, connection, durable.PageSize, new CommandScope.Direct(connection.Database))),
            }
            select interpreter)
            .BracketFail()
            .MapFail(ValkeyConnection.Faulted);

    private static IO<Option<(string Policy, bool Evicts)>> Eviction(IServer server)
        => IO
            .liftVAsync(env => server.Diagnostics.InfoAsync("memory", cancellationToken: env.Token))
            .Map(static sections => toSeq(sections.SelectMany(static section => section))
                .Find(static entry => entry.Key is "maxmemory_policy")
                .Map(static entry => (Policy: entry.Value, Evicts: entry.Value is not "noeviction")))
        | @catch(
            static error => error.Exception.Exists(static thrown => new FaultContext(thrown).ErrorKind is RedisErrorKind.NoPermission or RedisErrorKind.UnknownCommand),
            static _ => IO.pure(Option<(string Policy, bool Evicts)>.None));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyConnection : IAsyncDisposable {
    private readonly Option<IDisposable> _traced;
    private readonly string _keyPrefix;

    private ValkeyConnection(ConnectionMultiplexer multiplexer, Option<IDisposable> traced, string keyPrefix)
        => (Multiplexer, Database, _traced, _keyPrefix) = (multiplexer, multiplexer.GetDatabase().WithKeyPrefix(keyPrefix), traced, keyPrefix);

    internal ConnectionMultiplexer Multiplexer { get; }

    internal IDatabase Database { get; }

    internal static IO<ValkeyConnection> Open(string configuration, Action<ConfigurationOptions> configure,
        Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> telemetry, string keyPrefix = "")
        => useAsync(IO.liftAsync(() => {
                ConfigurationOptions options = ConfigurationOptions.Parse(configuration);
                configure(options);
                _ = telemetry.Iter(stated => options.LoggerFactory = stated.Loggers);
                return ConnectionMultiplexer.ConnectAsync(options);
            }))
            .Map(connection => new ValkeyConnection(connection, telemetry.Map(stated => stated.Tracing.AddConnection(connection)), keyPrefix))
            .BracketFail();

    public ValueTask DisposeAsync() => _traced.Iter(static held => held.Dispose()).Return(Multiplexer.DisposeAsync);

    internal IO<TResult> RunBatch<TResult>(Func<CommandScope.Batch, Fin<IO<IO<TResult>>>> plan)
        => from batch in IO.lift(() => new CommandScope.Batch(Database.CreateBatch()))
           from read in IO.lift(() => plan(batch)).Flatten()
           from sent in IO.lift(batch.Pending.Execute).MapFail(Faulted)
           from completed in batch.Completions.Value.Map<K<IO, Unit>>(static effect => effect).PartitionFallible().As()
           from settled in (completed.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(completed.Fails))).MapFail(Faulted)
           from result in read
           select result;

    internal static IO<IO<Option<long>>> Publish(IRespKeyspaceTarget target, string channel, string message) {
        string payload = NoticePayload.Encoded(message, ChangeKind.Channel);
        return IO.lift(env => target.PubSub.PublishAsync(RedisChannel.Literal(channel), payload, cancellationToken: env.Token).AsTask())
            .MapFail(Faulted)
            .Map(static sent => IO.liftAsync(env => sent.WaitAsync(env.Token)).Map(static count => Some(count)).MapFail(Faulted));
    }

    internal Fin<IO<IO<Source<ChangeNotice>>>> Watch(IO<Instant> now, string channel, Option<string> prefix)
        => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
                .liftIO<IO, (Channel<Unit> Resets, ChannelMessageQueue Messages)>(
                    (from resets in IO.lift(static () => Channel.CreateUnbounded<Unit>(new UnboundedChannelOptions { SingleReader = true }))
                     let restored = new EventHandler<ConnectionFailedEventArgs>((_, _) => ignore(resets.Writer.TryWrite(unit)))
                     from reconnecting in use(
                         IO.lift(() => Multiplexer.ConnectionRestored += restored),
                         subscription => IO.lift(() => {
                             Multiplexer.ConnectionRestored -= restored;
                             _ = resets.Writer.TryComplete();
                         }))
                     from queue in use(
                         IO.liftAsync(() => Multiplexer.GetSubscriber().SubscribeAsync(RedisChannel.Literal(_keyPrefix + channel))),
                         static held => IO.liftAsync(() => held.UnsubscribeAsync().ToUnit()))
                     from initial in IO.lift(() => ignore(resets.Writer.TryWrite(unit)))
                     select (resets, queue)).MapFail(Faulted))
                .Bind(feeds => Notices(now, channel, feeds.Resets, feeds.Messages).runSource))
            .Filter(notice => notice.Matches(prefix))));

    private static Source<ChangeNotice> Notices(IO<Instant> now, string channel, Channel<Unit> resets, ChannelMessageQueue messages)
        => Source.merge(
            from _ in Source.lift(resets)
            from at in MonadIO.liftIO<Source, Instant>(now).As()
            select new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at),
            from message in Source.lift(messages)
            from at in MonadIO.liftIO<Source, Instant>(now).As()
            select NoticePayload.Decoded(channel, message.Message.ToString(), at));

    internal static Error Faulted(Error error)
        => Error.Many(error.AsIterable().Map(static leaf => leaf switch {
            Fault<DataReason> => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(DataReason.Unavailable, typeof(ValkeyAddress), inner: leaf),
            _ => leaf.Exception.Bind(Classified).Map<Error>(reason => Fault.Of(reason, typeof(ValkeyAddress), inner: leaf)).IfNone(leaf),
        }).ToSeq());

    private static Option<DataReason> Classified(Exception thrown)
        => (thrown, new FaultContext(thrown).ErrorKind) switch {
            (MessagePackSerializationException, _) => DataReason.Corrupt,
            (SyntheticTimeoutException, _) => DataReason.TimedOut,
            (FusionCacheInvalidOptionsException, _) => DataReason.Invalid,
            (_, RedisErrorKind.ConnectionFault or RedisErrorKind.Timeout or RedisErrorKind.Loading or RedisErrorKind.ReadOnly or RedisErrorKind.ClusterDown
                or RedisErrorKind.MasterDown or RedisErrorKind.TryAgain or RedisErrorKind.NoReplicas or RedisErrorKind.Misconfigured
                or RedisErrorKind.UnknownRedirectTarget) => DataReason.Unavailable,
            (_, RedisErrorKind.NoPermission or RedisErrorKind.NoAuth or RedisErrorKind.WrongPass or RedisErrorKind.NotPermitted) => DataReason.AccessDenied,
            (_, RedisErrorKind.OutOfMemory or RedisErrorKind.Busy or RedisErrorKind.MaxClients) => DataReason.Throttled,
            (not (RedisCommandException or ArgumentException), RedisErrorKind.None) => Optional(thrown.InnerException).Bind(Classified),
            _ => DataReason.Invalid,
        };
}
