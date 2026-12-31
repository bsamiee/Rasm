using Microsoft.Extensions.Logging;
using Nerdbank.MessagePack;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using StackExchange.Redis;
using StackExchange.Redis.Availability;
using StackExchange.Redis.KeyspaceIsolation;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Databases.Valkey;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ValkeyConnection : IAsyncDisposable {
    private readonly Option<IDisposable> _traced;
    private readonly ConfigurationOptions _parsedOptions;
    private readonly string _keyPrefix;
    private readonly string? _channelPrefix;
    private long _connectionEpoch;
    private int _disposed;
    private volatile bool _scriptCache = true;

    internal ConnectionMultiplexer Multiplexer { get; }
    internal IDatabase Database { get; }
    internal ValkeyPubSubMode PubSub { get; }

    private ValkeyConnection(
        ConnectionMultiplexer multiplexer,
        ConfigurationOptions parsedOptions,
        Option<IDisposable> traced,
        string keyPrefix,
        ValkeyPubSubMode pubSub) {
        Multiplexer = multiplexer;
        _parsedOptions = parsedOptions;
        _keyPrefix = NormalizeKeyPrefix(keyPrefix);
        Database = multiplexer.GetDatabase().WithKeyPrefix(_keyPrefix);
        _traced = traced;
        _channelPrefix = (string?)parsedOptions.ChannelPrefix;
        PubSub = pubSub;
        Multiplexer.ConnectionRestored += OnConnectionRestored;
    }

    internal ConfigurationOptions ConnectionOptions => _parsedOptions.Clone();
    internal long ConnectionEpoch => Volatile.Read(ref _connectionEpoch);

    // --- [LIFECYCLE]

    internal static IO<ValkeyConnection> Open(
        string configuration,
        Option<Action<ConfigurationOptions>> configure,
        Option<ILoggerFactory> loggers,
        Option<StackExchangeRedisInstrumentation> tracing,
        string keyPrefix = "",
        ValkeyPubSubMode pubSub = ValkeyPubSubMode.Global)
        => IO.lift(() => {
            ConfigurationOptions options = ConfigurationOptions.Parse(configuration);
            _ = loggers.Iter(factory => options.LoggerFactory = factory);
            _ = configure.Iter(apply => apply(options));
            return options;
        })
            .Bind(options => IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(options))
                .Transferring(connection => IO.lift(() => new ValkeyConnection(
                    connection, options, tracing.Map(stated => stated.AddConnection(connection)), keyPrefix, pubSub))));

    private void OnConnectionRestored(object? sender, ConnectionFailedEventArgs args) => Interlocked.Increment(ref _connectionEpoch);

    // --- [TOPOLOGY]

    internal IO<Unit> ValidateTopology()
        => PubSub switch {
            ValkeyPubSubMode.Global => IO.pure(unit),
            ValkeyPubSubMode.Sharded => IO.lift(() => {
                Seq<IServer> primaries = ConnectedPrimaries(Multiplexer);
                bool validPrefix = _channelPrefix?.Contains('{', StringComparison.Ordinal) is not true;
                bool supported = validPrefix && !primaries.IsEmpty && primaries.ForAll(static server => server.ServerType is ServerType.Cluster && server.Features.ShardedPubSub);
                return Fault.Unless(supported, StorageReason.Unsupported, (Engine: typeof(ValkeyInterpreter), PubSub, Primaries: primaries.Count));
            }),
        };

    internal IO<Unit> AssertEvictionPolicy(bool expectEvicting, ValkeyEvictionCheck check, ValkeyMode mode)
        => check switch {
            ValkeyEvictionCheck.Skip => IO.pure(unit),
            ValkeyEvictionCheck.RequireKnown => VerifyEviction(expectEvicting, allowUnknown: false, check, mode),
            ValkeyEvictionCheck.AllowUnknown => VerifyEviction(expectEvicting, allowUnknown: true, check, mode),
        };

    internal IO<Unit> RequireStreams()
        => IO.lift(() => {
            Seq<IServer> primaries = ConnectedPrimaries(Multiplexer);
            return Fault.Unless(
                !primaries.IsEmpty && primaries.ForAll(static server => server.Features.Streams),
                StorageReason.Unsupported,
                (Engine: typeof(ValkeyInterpreter), Feature: "Streams"));
        });

    private IO<Unit> VerifyEviction(bool expectEvicting, bool allowUnknown, ValkeyEvictionCheck check, ValkeyMode mode)
        => ProbeEvictionPolicies().Bind(results => {
            Seq<(string Policy, bool Evicts)> known = results.Somes().Strict();
            bool mismatched = known.Exists(policy => policy.Evicts != expectEvicting);
            bool missing = results.IsEmpty || results.Exists(static item => item.IsNone);
            return IO.lift(Fault.Unless(
                !mismatched && (allowUnknown || !missing),
                StorageReason.Invalid,
                (Mode: mode, Check: check, Observed: known, UnknownPrimaries: results.Count - known.Count)));
        });

    private IO<Seq<Option<(string Policy, bool Evicts)>>> ProbeEvictionPolicies() {
        if (_parsedOptions.AllowAdmin)
            return ConnectedPrimaries(Multiplexer).Traverse(ReadEvictionPolicy).As();

        ConfigurationOptions probeOptions = _parsedOptions.Clone();
        probeOptions.AllowAdmin = true;
        return IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(probeOptions))
            .Using(static probe => ConnectedPrimaries(probe).Traverse(ReadEvictionPolicy).As())
            | @catch(
                static error => error.Exception.Exists(static thrown =>
                    new FaultContext(thrown).ErrorKind is RedisErrorKind.NoPermission or RedisErrorKind.UnknownCommand or RedisErrorKind.NotPermitted),
                static _ => IO.pure(Seq<Option<(string Policy, bool Evicts)>>()));
    }

    private static Seq<IServer> ConnectedPrimaries(ConnectionMultiplexer multiplexer)
        => toSeq(multiplexer.GetServers()).Filter(static server => server is { IsConnected: true, IsReplica: false }).Strict();

    private static IO<Option<(string Policy, bool Evicts)>> ReadEvictionPolicy(IServer server)
        => IO.liftVAsync(env => server.Diagnostics.InfoAsync("memory", cancellationToken: env.Token))
            .Map(static sections => toSeq(sections.SelectMany(static section => section))
                .Find(static entry => entry.Key is "maxmemory_policy")
                .Map(static entry => (Policy: entry.Value, Evicts: entry.Value is not "noeviction")))
        | @catch(
            static error => error.Exception.Exists(static thrown =>
                new FaultContext(thrown).ErrorKind is RedisErrorKind.NoPermission or RedisErrorKind.UnknownCommand or RedisErrorKind.NotPermitted),
            static _ => IO.pure(Option<(string Policy, bool Evicts)>.None));

    // --- [COMMANDS]

    internal async ValueTask<RespResult> EvaluateAsync(string script, RedisKey[] keys, RedisValue[] args, CancellationToken token) {
        CommandFlags flags = _scriptCache ? CommandFlags.None : CommandFlags.NoScriptCache;
        try {
            return await Database.Scripts.EvaluateAsync(script, keys, args, flags, token).ConfigureAwait(false);
        } catch (RedisServerException thrown) when (flags is CommandFlags.None
            && thrown.Kind is RedisErrorKind.UnknownCommand or RedisErrorKind.NoPermission or RedisErrorKind.NotPermitted) {
            _scriptCache = false;
            return await Database.Scripts.EvaluateAsync(script, keys, args, CommandFlags.NoScriptCache, token).ConfigureAwait(false);
        }
    }

    internal static Execution<T> Command<TReply, T>(CommandScope scope, Func<CancellationToken, Task<TReply>> send, Func<TReply, IO<T>> read,
        Func<TReply, Option<object>>? receipt = null)
        => scope is CommandScope.Batch batch
            ? Execution.Deferred(from reply in IO.lift(env => send(env.Token)).MapFail(Faulted)
                                 let answered = IO.liftAsync(() => reply).MapFail(Faulted)
                                 from kept in batch.Replies.SwapIO(replies => replies.Add(answered.Try().runFin.As()
                                     .Map(result => result.ToOption().Bind(value => receipt?.Invoke(value) ?? None))))
                                 select answered.Bind(read))
            : Execution.Direct(IO.liftAsync(env => send(env.Token)).MapFail(Faulted),
                receipt is null ? null : answer => receipt(answer).ValueUnsafe()).Then(read);

    internal IO<TResult> RunBatch<TResult>(Func<CommandScope.Batch, Fin<Execution<TResult>>> plan)
        => IO.lift(() => new CommandScope.Batch(Database.BeginBatch())).Using(
            batch => from prepared in IO.lift(() => plan(batch))
                     from read in prepared.Submit()
                     from result in IO.liftVAsync(env => Settled(batch, read, env).Uninterrupted.RunAsync(env))
                     select result,
            static batch => IO.lift(batch.Pending.Dispose));

    private static IO<TResult> Settled<TResult>(CommandScope.Batch batch, IO<TResult> read, EnvIO caller)
        => from sent in IO.liftVAsync(() => batch.Pending.ExecuteAsync(caller.Token).ToUnit()).Try().runFin.As()
           from discarded in when(sent.IsFail, IO.lift(batch.Pending.Dispose))
           from receipts in batch.Replies.Value.ChooseM(identity)
           from result in sent.Match(
               Succ: _ => IO.liftVAsync(() => read.RunAsync(caller)).MapFail(error => StorageFailure.After(receipts, error)),
               Fail: error => IO.fail<TResult>(new StorageFailure(WriteDisposition.Unknown, receipts, Faulted(error))))
           select result;

    // --- [CHANNELS]

    internal static string NormalizeKeyPrefix(string keyPrefix) {
        int open = keyPrefix.IndexOf('{', StringComparison.Ordinal);
        if (open < 0)
            return keyPrefix;
        int close = keyPrefix.IndexOf('}', open + 1, StringComparison.Ordinal);
        return close > open + 1 ? keyPrefix : $"{{{Uri.EscapeDataString(keyPrefix)}}}:";
    }

    internal (string Channel, string Command) ScriptNotice(string name) {
        string channel = _channelPrefix + _keyPrefix + LogicalChannel(name);
        string command = PubSub switch {
            ValkeyPubSubMode.Global => "PUBLISH",
            ValkeyPubSubMode.Sharded => "SPUBLISH",
        };
        return (channel, command);
    }

    internal RedisChannel NoticeChannel(string name, bool prefixed) {
        string target = prefixed ? _keyPrefix + LogicalChannel(name) : LogicalChannel(name);
        return PubSub switch {
            ValkeyPubSubMode.Global => RedisChannel.Literal(target),
            ValkeyPubSubMode.Sharded => RedisChannel.Sharded(target),
        };
    }

    private string LogicalChannel(string name)
        => PubSub switch {
            ValkeyPubSubMode.Global => name,
            ValkeyPubSubMode.Sharded => $"{{{(name.Length is 0 ? ":" : Uri.EscapeDataString(name))}}}",
        };

    // --- [NOTICES]

    internal Execution<Option<long>> Publish(CommandScope scope, string channel, string message)
        => Command(scope, token => scope.Target.PubSub.PublishAsync(NoticeChannel(channel, prefixed: false),
            NoticePayload.Encoded(message, ChangeKind.Channel), cancellationToken: token).AsTask(), static count => IO.pure(Some(count)),
            count => Some<object>((Channel: channel, Subscribers: count)));

    internal Execution<WatchSubscription> OpenWatch(IO<Instant> now, string channel, Option<string> prefix) {
        RedisChannel wire = NoticeChannel(channel, prefixed: true);
        return Execution.Direct(WatchSubscription.FromEvents<string>(channel, prefix,
                enqueue => IO.lift(() => {
                    EventHandler<ConnectionFailedEventArgs> restored = (_, _) => enqueue(None);
                    Multiplexer.ConnectionRestored += restored;
                    return restored;
                })
                    .Transferring(
                        restored => IO.liftAsync(env => AwaitRegistrationAsync(RegisterAsync, env.Token))
                            .Transferring(queue => IO.lift(() => {
                                enqueue(None);
                                queue.OnMessage(message => enqueue(Some(message.Message.ToString())));
                                return Detach(restored).Ensuring(Unsubscribe(queue));
                            }), Unsubscribe),
                        Detach)
                    .MapFail(Faulted),
                item => now.Map(at => NoticePayload.Decoded(channel, item, at))));

        Task<ChannelMessageQueue> RegisterAsync() => Multiplexer.GetSubscriber().SubscribeAsync(wire);
    }

    private static async Task<ChannelMessageQueue> AwaitRegistrationAsync(Func<Task<ChannelMessageQueue>> register, CancellationToken token) {
        Task<ChannelMessageQueue> pending = register();
        try {
            return await pending.WaitAsync(token).ConfigureAwait(false);
        } catch (OperationCanceledException) when (token.IsCancellationRequested) {
            _ = pending.ContinueWith(static completed => {
                _ = completed.Exception;
                _ = Optional(completed is { IsCompletedSuccessfully: true, Result: { } queue } ? queue : null)
                    .Iter(static queue => Try.lift(() => queue.Unsubscribe(CommandFlags.FireAndForget)).Run());
            }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
            throw;
        }
    }

    private IO<Unit> Detach(EventHandler<ConnectionFailedEventArgs> restored) => IO.lift(() => Multiplexer.ConnectionRestored -= restored);

    private static IO<Unit> Unsubscribe(ChannelMessageQueue queue)
        => IO.liftAsync(() => queue.UnsubscribeAsync().ToUnit())
            .IfFail(static error => error.HasException<RedisException>() ? unitIO : IO.fail<Unit>(error));

    // --- [FAULTS]

    internal static Error Faulted(Error error)
        => Error.Many(error.FoldM(static leaf => Seq(leaf switch {
            _ when leaf.IsType<Fault<StorageReason>>() || leaf.IsType<StorageFailure>() => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(StorageReason.Unavailable, typeof(ValkeyAddress), inner: leaf),
            _ when leaf.Exception.Bind(UnwrappedFault) is { IsSome: true } unwrapped => unwrapped.IfNone(leaf),
            _ => leaf.Exception.Bind(Classified).Map<Error>(reason => Fault.Of(reason, typeof(ValkeyAddress), inner: leaf)).IfNone(leaf),
        })).As());

    private static Option<Error> UnwrappedFault(Exception thrown)
        => thrown switch {
            ErrorException err when err.ToError() is var original && original.IsType<Fault<StorageReason>>() => Some(original),
            { InnerException: { } inner } => UnwrappedFault(inner),
            _ => None,
        };

    private static Option<StorageReason> Classified(Exception thrown)
        => (thrown, new FaultContext(thrown).ErrorKind) switch {
            (MessagePackSerializationException, _) => StorageReason.Corrupt,
            (FusionCacheSerializationException, _) => Optional(thrown.InnerException).Bind(Classified) || Some(StorageReason.Corrupt),
            (SyntheticTimeoutException, _) => StorageReason.TimedOut,
            (FusionCacheInvalidOptionsException, _) => StorageReason.Invalid,
            (_, RedisErrorKind.WrongType) => StorageReason.Corrupt,
            (_, RedisErrorKind.ConnectionFault or RedisErrorKind.Timeout or RedisErrorKind.Loading or RedisErrorKind.ReadOnly or RedisErrorKind.ClusterDown
                or RedisErrorKind.MasterDown or RedisErrorKind.TryAgain or RedisErrorKind.NoReplicas or RedisErrorKind.Misconfigured
                or RedisErrorKind.UnknownRedirectTarget) => StorageReason.Unavailable,
            (_, RedisErrorKind.NoPermission or RedisErrorKind.NoAuth or RedisErrorKind.WrongPass or RedisErrorKind.NotPermitted) => StorageReason.AccessDenied,
            (_, RedisErrorKind.OutOfMemory or RedisErrorKind.Busy or RedisErrorKind.MaxClients) => StorageReason.Throttled,
            (not (RedisCommandException or ArgumentException), RedisErrorKind.None) => Optional(thrown.InnerException).Bind(Classified),
            _ => StorageReason.Invalid,
        };

    // --- [CLEANUP]

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0
            ? new(IO.lift(() => {
                Multiplexer.ConnectionRestored -= OnConnectionRestored;
                _ = _traced.Iter(static held => held.Dispose());
            }).Ensuring(IO.liftVAsync(() => Multiplexer.DisposeAsync().ToUnit())).RunAsync(CancellationToken.None).AsTask())
            : ValueTask.CompletedTask;
}
