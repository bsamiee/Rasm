using System.Text.Json;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Serialization;
using StackExchange.Redis;

namespace Rasm.Databases.TieredCache;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract record RegisteredCodec(string Region, string Identity) {
    internal abstract Type ValueType { get; }
}

internal sealed record RegisteredCodec<TValue>(string Region, string Identity, StoreCodec<TValue> Codec) : RegisteredCodec(Region, Identity) {
    internal override Type ValueType => typeof(TValue);
}

public sealed record TieredCacheAddress(
    string Name,
    Option<(string Configuration, string KeyPrefix)> Distributed = default,
    Option<string> Backplane = default,
    Option<CacheEntryPolicy> DefaultPolicy = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress, IHostedStoreAddress {
    public bool InvalidateAcrossNodes { get; init; } = true;

    public Option<long> MemorySizeLimit { get; init; } = 10_000L;

    public Option<Action<ConfigurationOptions>> ConfigureConnection { get; init; }

    public bool AllowAdHocCodecs { get; init; }

    internal Seq<RegisteredCodec> Codecs { get; init; }

    internal Option<string> Invalidation => Backplane || (InvalidateAcrossNodes ? Distributed.Map(static held => held.Configuration) : None);

    internal Option<CacheTiers> Shared { get; init; }

    internal Option<ILoggerFactory> Loggers { get; init; }

    internal Option<StackExchangeRedisInstrumentation> Tracing { get; init; }

    public TieredCacheAddress WithCodec<TValue>(string region, StoreCodec<TValue> codec, Option<string> identity = default)
        => this with {
            Codecs = Codecs.Add(new RegisteredCodec<TValue>(
                region,
                identity.IfNone(() => $"{Uri.EscapeDataString(region)}:{typeof(TValue).FullName ?? typeof(TValue).Name}:{codec.Kind.Key}"),
                codec)),
        };

    internal Fin<TieredCacheAddress> Validated() {
        Fin<Unit> basics = (
                Fault.Unless(!string.IsNullOrWhiteSpace(Name), StorageReason.Invalid, this),
                Fault.Unless(MemorySizeLimit.ForAll(static limit => limit >= 1L), StorageReason.Invalid, (Name, MemorySizeLimit)),
                DefaultPolicy.Traverse(static policy => policy.Validated()).As().Map(static _ => unit))
            .Apply(static (_, _, _) => unit)
            .As();
        return basics.Bind(_ => ValidateCodecs()).Map(_ => this);
    }

    private Fin<Unit> ValidateCodecs()
        => (Codecs.Find(static entry => string.IsNullOrWhiteSpace(entry.Identity))
                || toSeq(Codecs.AsEnumerable().GroupBy(static entry => entry.Identity, StringComparer.Ordinal)
                    .SelectMany(static group => group.Skip(1))
                    .Concat(Codecs.AsEnumerable().GroupBy(static entry => (entry.Region, entry.ValueType))
                        .SelectMany(static group => group.Skip(1)))).Head)
            .Match<Fin<Unit>>(
                Some: conflict => Fault.Of(StorageReason.Invalid, (Name, conflict.Region, conflict.ValueType, conflict.Identity)),
                None: static () => unit);

    TelemetryPlan IHostedStoreAddress.Telemetry
        => new(Redis: Distributed.IsSome || Invalidation.IsSome,
            CacheTraces: new CacheLevels(Memory: false, Distributed: true, Backplane: Invalidation.IsSome),
            CacheMetrics: new CacheLevels(Memory: true, Distributed: Distributed.IsSome, Backplane: Invalidation.IsSome));

    StoreAddress IHostedStoreAddress.Hosted(IServiceProvider provider) => this with {
        Loggers = Optional(provider.GetService<ILoggerFactory>()),
        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
    };

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Shared.Match(
            Some: held => IO.pure<StoreInterpreter>(new TieredCacheInterpreter(now, held)),
            None: () => CacheTiers.Open(this)
                .Map<StoreInterpreter>(built => new TieredCacheInterpreter(now, built, Some(built.DisposeAsync)))
                .MapFail(ValkeyConnection.Faulted));
}
