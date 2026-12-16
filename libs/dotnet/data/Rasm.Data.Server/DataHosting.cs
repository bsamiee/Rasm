using System.Diagnostics;
using ClickHouse.Driver.Diagnostic;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Npgsql;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Rasm.Data.Server.Caching;
using Rasm.Data.Server.ClickHouse;
using Rasm.Data.Server.Postgres;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.MicrosoftHybridCache;

namespace Rasm.Data.Server;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class StoreHost(IO<Store> open, Atom<Option<Store>> opened) : IHostedLifecycleService {
    public Task StartingAsync(CancellationToken cancellationToken) => open.Bind(store => opened.SwapIO(_ => Some(store))).RunAsync(cancellationToken).AsTask();

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StartedAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppingAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppedAsync(CancellationToken cancellationToken)
        => opened.Value.Traverse(static store => IO.liftVAsync(() => store.DisposeAsync().ToUnit())).As().RunAsync(cancellationToken).AsTask();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class DataHosting {
    private static readonly ActivitySource s_source = new("Rasm.Data", typeof(Store).Assembly.GetName().Version?.ToString());
    private static readonly Marten.Services.OpenTelemetryOptions s_marten = new();

    extension(IServiceCollection services) {
        public IServiceCollection AddDataStore(StoreAddress address, Option<string> key = default, Option<ExecutionPolicy> policy = default) {
            Atom<Option<Store>> opened = Atom(Option<Store>.None);
            Func<Store> store = () => opened.Value.IfNone(() => throw new InvalidOperationException($"{address.GetType().Name} opens when its host starts"));
            ExecutionPolicy traced = policy.Map(static held => held with { Trace = held.Trace || Some(s_source) }).IfNone(static () => new ExecutionPolicy(Trace: s_source));
            (Func<TracerProviderBuilder, TracerProviderBuilder> Tracing, Func<MeterProviderBuilder, MeterProviderBuilder> Metrics) telemetry = address switch {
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
            return key
                .Match(Some: name => services.AddKeyedSingleton(name, (_, _) => store()), None: () => services.AddSingleton(_ => store()))
                .AddSingleton<IHostedService>(provider => new StoreHost(
                    (address switch {
                        ValkeyAddress valkey => valkey with { Instrumentation = Some(provider.GetRequiredService<StackExchangeRedisInstrumentation>()) },
                        TieredCacheAddress tiered => tiered with {
                            Cache = Optional(provider.GetKeyedService<IFusionCache>(tiered.Name)),
                            Instrumentation = Some(provider.GetRequiredService<StackExchangeRedisInstrumentation>()),
                        },
                        _ => address,
                    }).Open(IO.lift(Optional(provider.GetService<TimeProvider>()).IfNone(TimeProvider.System).GetCurrentInstant), traced),
                    opened))
                .ConfigureOpenTelemetryTracerProvider(builder => telemetry.Tracing(builder.AddSource(s_source.Name)))
                .ConfigureOpenTelemetryMeterProvider(builder => telemetry.Metrics(builder));
        }

        public IServiceCollection AddDataHybridCache(TieredCacheAddress address)
            => services
                .AddKeyedSingleton(address.Name, (provider, _) => (address with { Instrumentation = Some(provider.GetRequiredService<StackExchangeRedisInstrumentation>()) }).Build())
                .AddKeyedSingleton<HybridCache>(address.Name, static (provider, name) => new FusionHybridCache(provider.GetRequiredKeyedService<IFusionCache>(name)))
                .AddSingleton(provider => provider.GetRequiredKeyedService<HybridCache>(address.Name))
                .AddDataStore(address, Some(address.Name));
    }
}
