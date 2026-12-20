using System.Globalization;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Databases.TieredCache;
using Rasm.Traversals;
using StackExchange.Redis;

namespace Rasm.Databases.Valkey;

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
                StorageReason.Invalid,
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
                (Fault.Unless(Mode is not ValkeyMode.DurableKeyValue { PageSize: < 1 }, StorageReason.Invalid, Mode),
                    Fault.Unless(Enum.IsDefined(EvictionCheck), StorageReason.Invalid, EvictionCheck),
                    Fault.Unless(Enum.IsDefined(PubSub), StorageReason.Invalid, PubSub))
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

    public Fin<StreamCursor> Validated() => Fault.Unless(Position(Id).IsSome, StorageReason.Invalid, this).Map(_ => this);

    internal static Option<(ulong Milliseconds, ulong Sequence)> Position(string text)
        => text switch {
            "0" => Some((0UL, 0UL)),
            _ when text.IndexOf('-', StringComparison.Ordinal) is > 0 and var dash
                && ulong.TryParse(text.AsSpan(0, dash), NumberStyles.None, CultureInfo.InvariantCulture, out ulong milliseconds)
                && ulong.TryParse(text.AsSpan(dash + 1), NumberStyles.None, CultureInfo.InvariantCulture, out ulong sequence)
                => Some((milliseconds, sequence)),
            _ => None,
        };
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
                    Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(
                        !string.IsNullOrWhiteSpace(channel) && Enum.IsDefined(kind) && maxLength.ForAll(static limit => limit >= 1L),
                        StorageReason.Invalid,
                        (Channel: channel, Kind: kind, MaxLength: maxLength)))
                .Apply(static (_, _) => unit)
                .As()
                .Bind(_ => engine.AppendStream(channel, key, kind, data, maxLength, approximate)));

    public static Operation<StreamNoticeBatch> Read(string channel, Option<StreamCursor> after = default, int limit = 256)
        => Operation.For<ValkeyInterpreter, StreamNoticeBatch>(
            Replay.Idempotent,
            (engine, scope) => (
                    Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(!string.IsNullOrWhiteSpace(channel) && limit >= 1, StorageReason.Invalid, (Channel: channel, Limit: limit)),
                    after.Traverse(static cursor => cursor.Validated()).As())
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => engine.ReadStream(channel, after, limit)));
}
