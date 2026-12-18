using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Nerdbank.MessagePack;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Traversals;
using StackExchange.Redis;
using StackExchange.Redis.Availability;
using StackExchange.Redis.KeyspaceIsolation;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Data.Server.Valkey;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyConnection : IAsyncDisposable {

    // --- [LIFECYCLE]

    private readonly Option<IDisposable> _traced;
    private readonly string _keyPrefix;
    private readonly string _channelPrefix;

    private ValkeyConnection(ConnectionMultiplexer multiplexer, Option<IDisposable> traced, string keyPrefix, RedisChannel channelPrefix)
        => (Multiplexer, Database, _traced, _keyPrefix, _channelPrefix) = (
            multiplexer, multiplexer.GetDatabase().WithKeyPrefix(keyPrefix), traced, keyPrefix, channelPrefix.ToString());

    internal ConnectionMultiplexer Multiplexer { get; }

    internal IDatabase Database { get; }

    internal static IO<ValkeyConnection> Open(string configuration, Action<ConfigurationOptions> configure,
        Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> telemetry, string keyPrefix = "")
        => from options in IO.lift(() => ConfigurationOptions.Parse(configuration))
           from configured in IO.lift(() => {
               configure(options);
               _ = telemetry.Iter(stated => options.LoggerFactory = stated.Loggers);
           })
           from opened in IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(options))
               .Transferring(connection => IO.lift(() => new ValkeyConnection(
                   connection, telemetry.Map(stated => stated.Tracing.AddConnection(connection)), keyPrefix, options.ChannelPrefix)))
           select opened;

    public ValueTask DisposeAsync() => _traced.Iter(static held => held.Dispose()).Return(Multiplexer.DisposeAsync);

    // --- [BATCH]

    internal IO<TResult> RunBatch<TResult>(Func<CommandScope.Batch, Fin<IO<IO<TResult>>>> plan)
        => from batch in IO.lift(() => new CommandScope.Batch(Database.CreateBatch()))
           from read in IO.lift(() => plan(batch)).Flatten()
           from sent in IO.lift(batch.Pending.Execute).MapFail(Faulted)
           from settled in IO.liftAsync(env => Task.WhenAll(batch.Writes.Value).WaitAsync(env.Token).ToUnit()).MapFail(Faulted)
           from result in read
           select result;

    // --- [NOTICES]

    internal string WireChannel(string name) => _channelPrefix + _keyPrefix + name;

    internal static IO<IO<Option<long>>> Publish(IRespKeyspaceTarget target, string channel, string message) {
        string payload = NoticePayload.Encoded(message, ChangeKind.Channel);
        return IO.lift(env => target.PubSub.PublishAsync(RedisChannel.Literal(channel), payload, cancellationToken: target is IBatch ? default : env.Token).AsTask())
            .MapFail(Faulted)
            .Map(static sent => IO.liftAsync(env => sent.WaitAsync(env.Token)).Map(static count => Some(count)).MapFail(Faulted));
    }

    internal Fin<IO<IO<Source<ChangeNotice>>>> Watch(IO<Instant> now, string channel, Option<string> prefix)
        => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
                .liftIO<IO, (Channel<Unit> Resets, ChannelMessageQueue Messages)>(
                    (from resets in IO.lift(static () => Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
                        SingleReader = true, FullMode = BoundedChannelFullMode.DropWrite,
                    }))
                     let restored = new EventHandler<ConnectionFailedEventArgs>((_, _) => ignore(resets.Writer.TryWrite(unit)))
                     from reconnecting in use(
                         IO.lift(() => Multiplexer.ConnectionRestored += restored).Map(_ => restored),
                         held => IO.lift(() => {
                             Multiplexer.ConnectionRestored -= held;
                             _ = resets.Writer.TryComplete();
                         }))
                     from queue in use(
                         IO.liftAsync(() => Multiplexer.GetSubscriber().SubscribeAsync(RedisChannel.Literal(_keyPrefix + channel))),
                         static held => IO.liftAsync(() => held.UnsubscribeAsync().ToUnit()))
                     from initial in IO.lift(() => ignore(resets.Writer.TryWrite(unit)))
                     select (resets, queue)).MapFail(Faulted))
                .Bind(feeds => SourceT.merge(
                    from _ in Source.lift(feeds.Resets).runSource
                    from at in now
                    select new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at),
                    from message in Source.lift(feeds.Messages).runSource
                    from at in now
                    select NoticePayload.Decoded(channel, message.Message.ToString(), at))))
            .Filter(notice => notice.Matches(prefix))));

    // --- [FAULTS]

    internal static Error Faulted(Error error)
        => Error.Many(error.FoldM(static leaf => Seq(leaf switch {
            Fault<DataReason> => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(DataReason.Unavailable, typeof(ValkeyAddress), inner: leaf),
            _ => leaf.Exception.Bind(Classified).Map<Error>(reason => Fault.Of(reason, typeof(ValkeyAddress), inner: leaf)).IfNone(leaf),
        })).As());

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
