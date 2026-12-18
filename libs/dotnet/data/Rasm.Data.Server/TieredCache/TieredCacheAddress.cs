using System.Text.Json;
using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Server.Valkey;

namespace Rasm.Data.Server.TieredCache;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TieredCacheAddress(
    string Name,
    Option<(string Configuration, string KeyPrefix)> Distributed = default,
    Option<string> Backplane = default,
    Option<CacheEntryPolicy> DefaultPolicy = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    public bool InvalidateAcrossNodes { get; init; } = true;

    internal Option<string> Invalidation => Backplane || (InvalidateAcrossNodes ? Distributed.Map(static held => held.Configuration) : None);

    internal Option<CacheTiers> Shared { get; init; }

    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Shared.Match(
            Some: held => IO.pure<StoreInterpreter>(new TieredCacheInterpreter(now, held)),
            None: () => IO.lift(() => CacheTiers.Create(this)
                    .Map<StoreInterpreter>(built => new TieredCacheInterpreter(now, built, Some(built.DisposeAsync))))
                .MapFail(ValkeyConnection.Faulted));
}
