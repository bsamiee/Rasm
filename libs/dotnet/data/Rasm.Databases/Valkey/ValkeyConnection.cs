using System.Collections.Generic;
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

namespace Rasm.Databases.Valkey;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyConnection : IAsyncDisposable {

    // --- [LIFECYCLE]

    private readonly Option<IDisposable> _traced;
    private readonly ConfigurationOptions _parsedOptions;
    private readonly string _keyPrefix;
    private readonly string? _channelPrefix;
    private long _connectionEpoch;
    private int _disposed;
    private volatile bool _scriptCache = true;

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

    internal ConnectionMultiplexer Multiplexer { get; }

    internal IDatabase Database { get; }

    internal ValkeyPubSubMode PubSub { get; }

    internal long ConnectionEpoch => Volatile.Read(ref _connectionEpoch);

    internal static ConfigurationOptions BuildOptions(
        string configuration,
        Option<ValkeyConnectionOptions> connectionOptions,
        Action<ConfigurationOptions> configure,
        Option<ILoggerFactory> loggers) {
        ConfigurationOptions options = ConfigurationOptions.Parse(configuration);
        _ = connectionOptions.Iter(stated => {
            _ = stated.User.Iter(value => options.User = value);
            _ = stated.Password.Iter(value => options.Password = value);
            _ = stated.Protocol.Iter(value => options.Protocol = value);
            _ = stated.Ssl.Iter(value => options.Ssl = value);
            _ = stated.SslHost.Iter(value => options.SslHost = value);
            _ = stated.SslClientAuthenticationOptions.Iter(value => options.SslClientAuthenticationOptions = value);
            _ = stated.BeforeSocketConnect.Iter(value => options.BeforeSocketConnect = value);
            _ = stated.ConnectTimeout.Iter(span => options.ConnectTimeout = Milliseconds(span));
            _ = stated.CommandTimeout.Iter(span => {
                int timeout = Milliseconds(span);
                options.SyncTimeout = timeout;
                options.AsyncTimeout = timeout;
            });
            _ = stated.KeepAlive.Iter(span => options.KeepAlive = (int)Math.Clamp(span.TotalSeconds, 1d, int.MaxValue));
            _ = stated.ClientName.Iter(value => options.ClientName = value);
        });
        _ = (connectionOptions.Bind(static stated => stated.Loggers) || loggers).Iter(factory => options.LoggerFactory = factory);
        configure(options);
        return options;

        static int Milliseconds(NodaTime.Duration span) => (int)Math.Clamp(span.TotalMilliseconds, 1d, int.MaxValue);
    }

    internal static IO<ValkeyConnection> Open(
        string configuration,
        Option<ValkeyConnectionOptions> connectionOptions,
        Action<ConfigurationOptions> configure,
        Option<ILoggerFactory> loggers,
        Option<StackExchangeRedisInstrumentation> tracing,
        string keyPrefix = "",
        ValkeyPubSubMode pubSub = ValkeyPubSubMode.Global)
        => from valid in IO.lift(connectionOptions.Traverse(static stated => stated.Validated()).As())
           from options in IO.lift(() => BuildOptions(configuration, connectionOptions, configure, loggers))
           from opened in IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(options))
               .Transferring(connection => IO.lift(() => new ValkeyConnection(
                   connection,
                   options,
                   tracing.Map(stated => stated.AddConnection(connection)),
                   keyPrefix,
                   pubSub)))
           select opened;

    public async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return;
        Multiplexer.ConnectionRestored -= OnConnectionRestored;
        _ = _traced.Iter(static held => held.Dispose());
        await Multiplexer.DisposeAsync().ConfigureAwait(false);
    }

    private void OnConnectionRestored(object? sender, ConnectionFailedEventArgs args) => Interlocked.Increment(ref _connectionEpoch);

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

    // --- [TOPOLOGY_POLICY]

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

    internal IO<Unit> RequireStreams()
        => IO.lift(() => {
            Seq<IServer> primaries = ConnectedPrimaries(Multiplexer);
            return Fault.Unless(
                !primaries.IsEmpty && primaries.ForAll(static server => server.Features.Streams),
                StorageReason.Unsupported,
                (Engine: typeof(ValkeyInterpreter), Feature: "Streams"));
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

    // --- [BATCH]

    internal IO<TResult> RunBatch<TResult>(Func<CommandScope.Batch, Fin<IO<IO<TResult>>>> plan)
        => from batch in IO.lift(() => new CommandScope.Batch(Database.CreateBatch()))
           from read in IO.lift(() => plan(batch)).Flatten()
           from sent in IO.lift(batch.Pending.Execute).MapFail(Faulted)
           from settled in IO.liftAsync(env => Task.WhenAll(batch.Writes.Value).WaitAsync(env.Token).ToUnit()).MapFail(Faulted)
           from result in read
           select result;

    // --- [PREFIX_CHANNELS]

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

    internal IO<IO<Option<long>>> Publish(IRespKeyspaceTarget target, string channel, string message) {
        string payload = NoticePayload.Encoded(message, ChangeKind.Channel);
        RedisChannel wire = NoticeChannel(channel, prefixed: false);
        return IO.lift(env => target.PubSub.PublishAsync(wire, payload, cancellationToken: target is IBatch ? default : env.Token).AsTask())
            .MapFail(Faulted)
            .Map(static sent => IO.liftAsync(env => sent.WaitAsync(env.Token)).Map(static count => Some(count)).MapFail(Faulted));
    }

    internal Fin<IO<IO<WatchSubscription>>> OpenWatch(IO<Instant> now, string channel, Option<string> prefix)
        => WatchSubscription.Start(channel, prefix, sink => IO.liftVAsync(async env => {
            const int QueueLimit = 256;
            RedisChannel wire = NoticeChannel(channel, prefixed: true);
            Lock queueGate = new();
            Queue<Option<string>> pending = new();
            Channel<Unit> signal = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
                SingleReader = true,
                FullMode = BoundedChannelFullMode.DropWrite,
            });
            CancellationTokenSource stopping = new();
            bool closed = false;

            void Enqueue(Option<string> payload) {
                lock (queueGate) {
                    if (closed)
                        return;
                    if (payload.IsNone || pending.Count >= QueueLimit) {
                        pending.Clear();
                        pending.Enqueue(None);
                    } else {
                        pending.Enqueue(payload);
                    }

                    _ = signal.Writer.TryWrite(unit);
                }
            }

            EventHandler<ConnectionFailedEventArgs> restored = (_, _) => Enqueue(None);
            ChannelMessageQueue? queue = null;
            Microsoft.VisualStudio.Threading.AsyncManualResetEvent completed = new();
            try {
                Multiplexer.ConnectionRestored += restored;
                queue = await Multiplexer.GetSubscriber().SubscribeAsync(wire).WaitAsync(env.Token).ConfigureAwait(false);
                Instant startedAt = await now.RunAsync(env).ConfigureAwait(false);
                sink.Invalidate(startedAt);
                queue.OnMessage(message => Enqueue(Some(message.Message.ToString())));
                _ = Task.Run(() => FinishPumpAsync(completed), CancellationToken.None);
            } catch {
                completed.Set();
                await StopAsync().ConfigureAwait(false);
                throw;
            }

            return IO.liftAsync(() => StopAsync().ToUnit());

            async Task FinishPumpAsync(Microsoft.VisualStudio.Threading.AsyncManualResetEvent finished) {
                try {
                    IO<Unit> pumping = IO.liftAsync(() => PumpAsync().ToUnit())
                        .MapFail(Faulted)
                        .IfFail(error => IO.lift(() => sink.Fail(error)));
                    _ = await pumping.RunAsync(CancellationToken.None).ConfigureAwait(false);
                } finally {
                    sink.Complete();
                    finished.Set();
                }
            }

            async Task PumpAsync() {
                List<Option<string>> batch = [];
                try {
                    while (await signal.Reader.WaitToReadAsync(stopping.Token).ConfigureAwait(false)) {
                        _ = signal.Reader.TryRead(out _);
                        batch.Clear();
                        lock (queueGate) {
                            while (pending.Count > 0)
                                batch.Add(pending.Dequeue());
                        }

                        foreach (Option<string> item in batch) {
                            Instant at = await now.RunAsync(stopping.Token).ConfigureAwait(false);
                            item.Match(
                                Some: payload => sink.Publish(NoticePayload.Decoded(channel, payload, at)),
                                None: () => sink.Invalidate(at));
                        }
                    }
                } catch (OperationCanceledException) when (stopping.IsCancellationRequested) { }
            }

            async Task StopAsync() {
                Multiplexer.ConnectionRestored -= restored;
                lock (queueGate) {
                    closed = true;
                    pending.Clear();
                    _ = signal.Writer.TryComplete();
                }

                try {
                    await stopping.CancelAsync().ConfigureAwait(false);
                } finally {
                    if (queue is not null) {
                        try {
                            await queue.UnsubscribeAsync().ConfigureAwait(false);
                        } catch (RedisException) { }
                    }

                    await completed.WaitAsync(CancellationToken.None).ConfigureAwait(false);
                    stopping.Dispose();
                }
            }
        })).MapFail(Faulted).Map(IO.pure);

    // --- [FAULTS]

    internal static Error Faulted(Error error)
        => Error.Many(error.FoldM(static leaf => Seq(leaf switch {
            Fault<StorageReason> => leaf,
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
}
