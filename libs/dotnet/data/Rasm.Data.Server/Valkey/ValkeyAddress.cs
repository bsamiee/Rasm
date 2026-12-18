using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Server.TieredCache;
using Rasm.Traversals;
using StackExchange.Redis;
using StackExchange.Redis.Availability;

namespace Rasm.Data.Server.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode {
        public int PageSize { get; init; } = 256;
    }
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress {
    public StoreCapabilities Capabilities
        => Mode switch {
            ValkeyMode.Cache => TieredCacheInterpreter.ValkeyCapabilities,
            ValkeyMode.DurableKeyValue => ValkeyInterpreter.Supported,
        };

    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(Fault.Unless(Mode is not ValkeyMode.DurableKeyValue { PageSize: < 1 }, DataReason.Invalid, Mode))
            .Bind(_ => ValkeyConnection.Open(Configuration, static parsed => parsed.AllowAdmin = true, Telemetry, KeyPrefix))
            .Transferring(connection =>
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
                            new TieredCacheAddress(nameof(ValkeyMode.Cache), (Configuration, KeyPrefix), DefaultPolicy: mode.DefaultPolicy) {
                                InvalidateAcrossNodes = false,
                                Telemetry = Telemetry,
                            },
                            connection)
                        .Map<StoreInterpreter>(tiered => new TieredCacheInterpreter(now, tiered, Some(tiered.DisposeAsync)))),
                    ValkeyMode.DurableKeyValue durable => IO.pure<StoreInterpreter>(
                        new ValkeyInterpreter(now, connection, durable.PageSize, new CommandScope.Direct(connection.Database))),
                }
                select interpreter)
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
