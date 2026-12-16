using System.Diagnostics;
using ClickHouse.Driver.Diagnostic;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Rasm.Data.Server.Caching;
using Rasm.Data.Server.ClickHouse;
using Rasm.Data.Server.Postgres;
using ZiggyCreatures.Caching.Fusion.MicrosoftHybridCache;

namespace Rasm.Data.Server;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class StoreHost(IO<Store> open, Func<Store> service) : IHostedLifecycleService {
    private readonly Atom<Option<Store>> _opened = Atom(Option<Store>.None);

    internal Store Opened => _opened.Value.IfNone(static () => throw new InvalidOperationException($"{nameof(Store)} opens when its host starts"));

    public Task StartingAsync(CancellationToken cancellationToken)
        => open.Bind(store => _opened.SwapIO(_ => Some(store))).Map(_ => service()).RunAsync(cancellationToken).AsTask();

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StartedAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppingAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppedAsync(CancellationToken cancellationToken) => Task.CompletedTask;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class DataHosting {
    private static readonly ActivitySource s_source = new("Rasm.Data", typeof(Store).Assembly.GetName().Version?.ToString());
    private static readonly Marten.Services.OpenTelemetryOptions s_marten = new();

    extension(IServiceCollection services) {
        public IServiceCollection AddDataStore(StoreAddress address, Option<string> key = default, Option<ExecutionPolicy> policy = default) {
            object registration = new();
            return services
                .AddKeyedSingleton<StoreHost>(registration, (provider, _) => new StoreHost(
                    Hosted(address, provider).Open(
                        IO.lift(Optional(provider.GetService<TimeProvider>()).IfNone(TimeProvider.System).GetCurrentInstant),
                        policy.Fold(new ExecutionPolicy(Trace: s_source), static (traced, stated) => stated with { Trace = stated.Trace || traced.Trace })),
                    () => provider.GetRequiredKeyedService<Store>(key.ValueUnsafe())))
                .AddKeyedSingleton<Store>(key.ValueUnsafe(), (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).Opened)
                .AddSingleton<IHostedService>(provider => provider.GetRequiredKeyedService<StoreHost>(registration))
                .ConfigureOpenTelemetryTracerProvider(builder => Sources(address).Tracing(builder.AddSource(s_source.Name)))
                .ConfigureOpenTelemetryMeterProvider(builder => Sources(address).Metrics(builder));
        }

        public IServiceCollection AddDataHybridCache(TieredCacheAddress address)
            => services
                .AddKeyedSingleton<TieredCache>(address.Name, (provider, _) => TieredCache.Of(address with { Telemetry = Telemetry(provider) }))
                .AddKeyedSingleton<HybridCache>(address.Name, static (provider, name) => new FusionHybridCache(provider.GetRequiredKeyedService<TieredCache>(name).Cache))
                .AddSingleton<HybridCache>(provider => provider.GetRequiredKeyedService<HybridCache>(address.Name))
                .AddDataStore(address, address.Name);
    }

    private static StoreAddress Hosted(StoreAddress address, IServiceProvider provider)
        => address switch {
            ValkeyAddress valkey => valkey with { Telemetry = Telemetry(provider) },
            TieredCacheAddress tiered => tiered with { Shared = Optional(provider.GetKeyedService<TieredCache>(tiered.Name)), Telemetry = Telemetry(provider) },
            ClickHouseAddress clickHouse => clickHouse with { Loggers = Optional(provider.GetService<ILoggerFactory>()) },
            _ => address,
        };

    private static Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry(IServiceProvider provider)
        => (provider.GetRequiredService<StackExchangeRedisInstrumentation>(), provider.GetService<ILoggerFactory>() ?? NullLoggerFactory.Instance);

    private static (Func<TracerProviderBuilder, TracerProviderBuilder> Tracing, Func<MeterProviderBuilder, MeterProviderBuilder> Metrics) Sources(StoreAddress address)
        => address switch {
            PostgresAddress => (
                static tracing => tracing.AddNpgsql().AddSource(s_marten.ActivitySource.Name),
                static metrics => metrics.AddNpgsqlInstrumentation().AddMeter(s_marten.Meter.Name)),
            ClickHouseAddress => (static tracing => tracing.AddSource(ClickHouseDiagnosticsOptions.ActivitySourceName), static metrics => metrics),
            ValkeyAddress => (static tracing => tracing.AddRedisInstrumentation(), static metrics => metrics),
            TieredCacheAddress => (
                static tracing => tracing.AddFusionCacheInstrumentation(static options => options.IncludeBackplane = true).AddRedisInstrumentation(),
                static metrics => metrics.AddFusionCacheInstrumentation(static options =>
                    (options.IncludeMemoryLevel, options.IncludeDistributedLevel, options.IncludeBackplane) = (true, true, true))),
            _ => (static tracing => tracing, static metrics => metrics),
        };
}
