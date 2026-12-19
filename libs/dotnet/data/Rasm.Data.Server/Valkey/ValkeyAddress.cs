using System.Globalization;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Server.TieredCache;
using Rasm.Traversals;
using StackExchange.Redis;

namespace Rasm.Data.Server.Valkey;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ValkeyPubSubMode {
    Global,
    Sharded,
}

public enum ValkeyEvictionCheck {
    RequireKnown,
    AllowUnknown,
    Skip,
}

public enum StreamGapKind {
    Trimmed,
    Disconnected,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ValkeyConnectionOptions {
    public Option<string> User { get; init; }

    public Option<string> Password { get; init; }

    public Option<RedisProtocol> Protocol { get; init; }

    public Option<bool> Ssl { get; init; }

    public Option<string> SslHost { get; init; }

    public Option<Func<string, SslClientAuthenticationOptions>> SslClientAuthenticationOptions { get; init; }

    public Option<Action<EndPoint, ConnectionType, Socket>> BeforeSocketConnect { get; init; }

    public Option<NodaTime.Duration> ConnectTimeout { get; init; }

    public Option<NodaTime.Duration> CommandTimeout { get; init; }

    public Option<NodaTime.Duration> KeepAlive { get; init; }

    public Option<string> ClientName { get; init; }

    public Option<ILoggerFactory> Loggers { get; init; }

    public Fin<ValkeyConnectionOptions> Validated()
        => Fault.Unless(
                ConnectTimeout.ForAll(static span => span > NodaTime.Duration.Zero)
                    && CommandTimeout.ForAll(static span => span > NodaTime.Duration.Zero)
                    && KeepAlive.ForAll(static span => span > NodaTime.Duration.Zero),
                DataReason.Invalid,
                this)
            .Map(_ => this);
}

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode {
        public int PageSize { get; init; } = 256;
    }
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress {
    public Option<ValkeyConnectionOptions> Connection { get; init; }

    public ValkeyEvictionCheck EvictionCheck { get; init; } = ValkeyEvictionCheck.RequireKnown;

    public ValkeyPubSubMode PubSub { get; init; } = ValkeyPubSubMode.Global;

    public StoreCapabilities Capabilities
        => Mode switch {
            ValkeyMode.Cache => TieredCacheInterpreter.ValkeyCapabilities,
            ValkeyMode.DurableKeyValue => ValkeyInterpreter.Supported,
        };

    internal Option<ILoggerFactory> Loggers { get; init; }

    internal Option<StackExchangeRedisInstrumentation> Tracing { get; init; }

    private Option<ILoggerFactory> EffectiveLoggers => Connection.Bind(static held => held.Loggers) || Loggers;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(
                (Fault.Unless(Mode is not ValkeyMode.DurableKeyValue { PageSize: < 1 }, DataReason.Invalid, Mode),
                    Fault.Unless(Enum.IsDefined(EvictionCheck), DataReason.Invalid, EvictionCheck),
                    Fault.Unless(Enum.IsDefined(PubSub), DataReason.Invalid, PubSub))
                .Apply(static (_, _, _) => unit)
                .As())
            .Bind(_ => ValkeyConnection.Open(Configuration, Connection, static _ => { }, EffectiveLoggers, Tracing, KeyPrefix, PubSub))
            .Transferring(connection =>
                from topology in connection.ValidateTopology()
                from eviction in connection.AssertEvictionPolicy(Mode is ValkeyMode.Cache, EvictionCheck, Mode)
                from interpreter in Mode switch {
                    ValkeyMode.Cache mode => CacheTiers.Open(
                            new TieredCacheAddress(nameof(ValkeyMode.Cache), (Configuration, KeyPrefix), DefaultPolicy: mode.DefaultPolicy) {
                                InvalidateAcrossNodes = false,
                                Connection = Connection,
                                Loggers = EffectiveLoggers,
                                Tracing = Tracing,
                            },
                            connection)
                        .Map<StoreInterpreter>(tiered => new TieredCacheInterpreter(now, tiered, Some(tiered.DisposeAsync))),
                    ValkeyMode.DurableKeyValue durable => IO.pure<StoreInterpreter>(
                        new ValkeyInterpreter(now, connection, durable.PageSize, new CommandScope.Direct(connection.Database))),
                }
                select interpreter)
            .MapFail(ValkeyConnection.Faulted);
}

public sealed record StreamCursor(string Id, Option<long> ConnectionEpoch = default) {
    public static StreamCursor Start { get; } = new("0-0");

    public Fin<StreamCursor> Validated() => Fault.Unless(TryParseId(Id, out _, out _), DataReason.Invalid, this).Map(_ => this);

    internal static bool TryParseId(string text, out long milliseconds, out long sequence) {
        if (text is "0") {
            milliseconds = 0L;
            sequence = 0L;
            return true;
        }

        int dash = text.IndexOf('-', StringComparison.Ordinal);
        if (dash <= 0 || dash == text.Length - 1) {
            milliseconds = 0L;
            sequence = 0L;
            return false;
        }

        return long.TryParse(text.AsSpan(0, dash), NumberStyles.None, CultureInfo.InvariantCulture, out milliseconds)
            && long.TryParse(text.AsSpan(dash + 1), NumberStyles.None, CultureInfo.InvariantCulture, out sequence);
    }
}

public sealed record StreamNotice(StreamCursor Cursor, string Key, ChangeKind Kind, Option<string> Data, Instant At);

public sealed record StreamNoticeBatch(Seq<StreamNotice> Notices, Option<StreamCursor> Next, Option<StreamGapKind> Gap);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ValkeyStreams {
    public static Operation<StreamCursor> Append(
        string channel,
        string key,
        ChangeKind kind,
        Option<string> data = default,
        Option<long> maxLength = default,
        bool approximate = true)
        => Operation.For<ValkeyInterpreter, StreamCursor>(
            Replay.Once,
            (engine, scope) => (
                    Scope.Writable(scope),
                    Fault.Unless(scope.IsNone, DataReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(
                        !string.IsNullOrWhiteSpace(channel) && Enum.IsDefined(kind) && maxLength.ForAll(static limit => limit >= 1L),
                        DataReason.Invalid,
                        (Channel: channel, Kind: kind, MaxLength: maxLength)))
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => engine.AppendStream(channel, key, kind, data, maxLength, approximate)));

    public static Operation<StreamNoticeBatch> Read(string channel, Option<StreamCursor> after = default, int limit = 256)
        => Operation.For<ValkeyInterpreter, StreamNoticeBatch>(
            Replay.Idempotent,
            (engine, scope) => (
                    Fault.Unless(scope.IsNone, DataReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(!string.IsNullOrWhiteSpace(channel) && limit >= 1, DataReason.Invalid, (Channel: channel, Limit: limit)),
                    after.Traverse(static cursor => cursor.Validated()).As())
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => engine.ReadStream(channel, after, limit)));
}
