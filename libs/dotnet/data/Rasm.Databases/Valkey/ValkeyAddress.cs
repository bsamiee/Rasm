using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Databases.TieredCache;
using Rasm.Storage.Caching;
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

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode {
        public int PageSize { get; init; } = 256;
        public int PruneBatchSize { get; init; } = 512;
    }
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress, IHostedStoreAddress {
    public Option<Action<ConfigurationOptions>> ConfigureConnection { get; init; }

    public ValkeyEvictionCheck EvictionCheck { get; init; } = ValkeyEvictionCheck.RequireKnown;

    public ValkeyPubSubMode PubSub { get; init; } = ValkeyPubSubMode.Global;

    internal Option<ILoggerFactory> Loggers { get; init; }

    internal Option<StackExchangeRedisInstrumentation> Tracing { get; init; }

    public StoreCapabilities Capabilities
        => Mode switch {
            ValkeyMode.Cache => TieredCacheInterpreter.ValkeyCapabilities,
            ValkeyMode.DurableKeyValue => ValkeyInterpreter.Supported,
        };

    TelemetryPlan IHostedStoreAddress.Telemetry
        => new(Redis: true, CacheTraces: Signals, CacheMetrics: Signals);

    private Option<CacheLevels> Signals => Mode is ValkeyMode.Cache ? Some(new CacheLevels(Memory: false, Distributed: true, Backplane: false)) : None;

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with {
        Loggers = Optional(provider.GetService<ILoggerFactory>()),
        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
    };

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(
                (Fault.Unless(Mode is not (ValkeyMode.DurableKeyValue { PageSize: < 1 } or ValkeyMode.DurableKeyValue { PruneBatchSize: < 1 }), StorageReason.Invalid, Mode),
                    Fault.Unless(Enum.IsDefined(EvictionCheck), StorageReason.Invalid, EvictionCheck),
                    Fault.Unless(Enum.IsDefined(PubSub), StorageReason.Invalid, PubSub))
                .Apply(static (_, _, _) => unit)
                .As())
            .Bind(_ => ValkeyConnection.Open(Configuration, ConfigureConnection, Loggers, Tracing, KeyPrefix, PubSub))
            .Transferring(connection =>
                from topology in connection.ValidateTopology()
                from eviction in connection.AssertEvictionPolicy(Mode is ValkeyMode.Cache, EvictionCheck, Mode)
                from interpreter in Mode switch {
                    ValkeyMode.Cache mode => CacheTiers.Open(
                            new TieredCacheAddress(nameof(ValkeyMode.Cache), (Configuration, KeyPrefix), DefaultPolicy: mode.DefaultPolicy) {
                                InvalidateAcrossNodes = false,
                                ConfigureConnection = ConfigureConnection,
                                Loggers = Loggers,
                                Tracing = Tracing,
                            },
                            connection)
                        .Map<StoreInterpreter>(tiered => new TieredCacheInterpreter(now, tiered, Some(tiered.DisposeAsync))),
                    ValkeyMode.DurableKeyValue durable => IO.pure<StoreInterpreter>(
                        new ValkeyInterpreter(now, connection, durable, new CommandScope.Direct(connection.Database))),
                }
                select interpreter)
            .MapFail(ValkeyConnection.Faulted);
}
