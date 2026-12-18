using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Serialization;
using ClickHouse.Driver.Diagnostic;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Rasm.Data.Server.ClickHouse;
using Rasm.Data.Server.Postgres;
using Rasm.Data.Server.TieredCache;
using Rasm.Data.Server.Valkey;
using Rasm.Traversals;
using ZiggyCreatures.Caching.Fusion.MicrosoftHybridCache;

namespace Rasm.Data.Server;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record NoticePayload([property: JsonPropertyName("k")] string Value, [property: JsonPropertyName("o")] ChangeKind Kind) {
    internal static string Encoded(string value, ChangeKind kind) => JsonSerializer.Serialize(new NoticePayload(value, kind), NoticeJson.Default.NoticePayload);

    internal static ChangeNotice Decoded(string channel, string payload, Instant at)
        => payload is ""
            ? new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at)
            : Try.lift(() => JsonSerializer.Deserialize(payload, NoticeJson.Default.NoticePayload))
                .Run()
                .ToOption()
                .Bind(Optional)
                .Filter(static held => Enum.IsDefined(held.Kind))
                .Map(held => held.Kind switch {
                    ChangeKind.Channel => new ChangeNotice(channel, "", held.Kind, held.Value, at),
                    ChangeKind.Upserted or ChangeKind.Deleted or ChangeKind.Invalidated or ChangeKind.Renamed => new ChangeNotice(channel, held.Value, held.Kind, None, at),
                })
                .IfNone(() => new ChangeNotice(channel, "", ChangeKind.Channel, payload, at));
}

[JsonSourceGenerationOptions(UseStringEnumConverter = true, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(NoticePayload))]
internal sealed partial class NoticeJson : JsonSerializerContext;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoreHost(IO<Store> open, Func<Store> service) : IHostedLifecycleService {
    private readonly Atom<Option<Store>> _opened = Atom(Option<Store>.None);

    internal Fin<Store> Opened => _opened.Value.ToFin(Fault.Of(DataReason.Unavailable, typeof(StoreHost)));

    public Task StartingAsync(CancellationToken cancellationToken) => open.Transferring(store => _opened.SwapIO(_ => Some(store)).Map(_ => service())).RunAsync(cancellationToken).AsTask();

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StartedAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppingAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppedAsync(CancellationToken cancellationToken) => Task.CompletedTask;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class StoreHosting {
    private static readonly ActivitySource s_source = new(typeof(Store).Namespace ?? nameof(Store), typeof(Store).Assembly.GetName().Version?.ToString());
    private static readonly Marten.Services.OpenTelemetryOptions s_marten = new();

    extension(IServiceCollection services) {
        public IServiceCollection AddStore(StoreAddress address, Option<string> key = default, Option<ExecutionPolicy> policy = default)
            => services.Register(address, key, policy, cacheRegistration: null);

        public IServiceCollection AddTieredCache(TieredCacheAddress address, Option<ExecutionPolicy> policy = default, Option<string> key = default) {
            string name = key.IfNone(address.Name);
            object registration = new();
            return services.Register(address, name, policy, registration)
                .AddKeyedSingleton(registration, (provider, _) => CacheTiers.Create(address with { Telemetry = Telemetry(provider) }).ThrowIfFail())
                .AddKeyedSingleton<HybridCache>(name, (provider, _) => new FusionHybridCache(provider.GetRequiredKeyedService<CacheTiers>(registration).Cache))
                .AddSingleton(provider => provider.GetRequiredKeyedService<HybridCache>(name));
        }

        private IServiceCollection Register(StoreAddress address, Option<string> key, Option<ExecutionPolicy> policy, object? cacheRegistration) {
            string? name = key.ValueUnsafe();
            _ = Fault.Unless(!services.Any(descriptor => descriptor.ServiceType == typeof(Store) && Equals(descriptor.ServiceKey, name)),
                DataReason.Taken, (Service: typeof(Store), Key: key)).ThrowIfFail();
            object registration = new();
            ExecutionPolicy execution = policy.Fold(new ExecutionPolicy(Trace: s_source), static (seed, stated) => stated with { Trace = stated.Trace || seed.Trace });
            return services
                .AddKeyedSingleton(registration, (provider, _) => new StoreHost(
                    (address switch {
                        PostgresAddress postgres => postgres with { Loggers = Optional(provider.GetService<ILoggerFactory>()) },
                        ValkeyAddress valkey => valkey with { Telemetry = Telemetry(provider) },
                        TieredCacheAddress tiered => tiered with {
                            Shared = Optional(cacheRegistration).Map(provider.GetRequiredKeyedService<CacheTiers>),
                            Telemetry = Telemetry(provider),
                        },
                        ClickHouseAddress clickHouse => clickHouse with { Loggers = Optional(provider.GetService<ILoggerFactory>()) },
                        _ => address,
                    }).Open(IO.lift(provider.GetRequiredService<TimeProvider>().GetCurrentInstant), execution),
                    () => provider.GetRequiredKeyedService<Store>(name)))
                .AddKeyedSingleton(name, (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).Opened.ThrowIfFail())
                .AddSingleton<IHostedService>(provider => provider.GetRequiredKeyedService<StoreHost>(registration))
                .ConfigureOpenTelemetryTracerProvider(builder => {
                    _ = builder.AddSource(execution.Trace.IfNone(s_source).Name);
                    _ = address switch {
                        PostgresAddress => builder.AddNpgsql().AddSource(s_marten.ActivitySource.Name),
                        ClickHouseAddress => builder.AddSource(ClickHouseDiagnosticsOptions.ActivitySourceName),
                        ValkeyAddress { Mode: ValkeyMode.Cache } => builder
                            .AddFusionCacheInstrumentation()
                            .AddRedisInstrumentation(),
                        ValkeyAddress => builder.AddRedisInstrumentation(),
                        TieredCacheAddress { Distributed.IsNone: true, Invalidation.IsNone: true } => builder.AddFusionCacheInstrumentation(),
                        TieredCacheAddress tiered => builder
                            .AddFusionCacheInstrumentation(options => options.IncludeBackplane = tiered.Invalidation.IsSome)
                            .AddRedisInstrumentation(),
                        _ => builder,
                    };
                })
                .ConfigureOpenTelemetryMeterProvider(builder => {
                    _ = address switch {
                        PostgresAddress => builder.AddNpgsqlInstrumentation().AddMeter(s_marten.Meter.Name),
                        ValkeyAddress { Mode: ValkeyMode.Cache } => builder.AddFusionCacheInstrumentation(static options => options.IncludeDistributedLevel = true),
                        TieredCacheAddress tiered => builder.AddFusionCacheInstrumentation(options =>
                            (options.IncludeMemoryLevel, options.IncludeDistributedLevel, options.IncludeBackplane) = (true, tiered.Distributed.IsSome, tiered.Invalidation.IsSome)),
                        _ => builder,
                    };
                });
        }
    }

    private static Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry(IServiceProvider provider)
        => Optional(provider.GetService<StackExchangeRedisInstrumentation>())
            .Map(tracing => (tracing, provider.GetService<ILoggerFactory>() ?? NullLoggerFactory.Instance));
}
