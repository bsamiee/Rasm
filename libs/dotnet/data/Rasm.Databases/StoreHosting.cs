using System.Diagnostics;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using NodaTime;
using Npgsql;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Rasm.Databases.ClickHouse;
using Rasm.Databases.Postgres;
using Rasm.Databases.TieredCache;
using Rasm.Databases.Valkey;
using Rasm.Traversals;

namespace Rasm.Databases;

// --- [MODELS] --------------------------------------------------------------------------

public closed record HostedStoreStatus {
    public sealed record Pending : HostedStoreStatus;

    public sealed record Starting : HostedStoreStatus;

    public sealed record Ready : HostedStoreStatus;

    public sealed record Failed(Error Cause) : HostedStoreStatus;

    public sealed record Stopping : HostedStoreStatus;

    public sealed record Stopped : HostedStoreStatus;

    public bool IsReady => this is Ready;
}

public sealed record HostedStoreReadiness(Option<string> Key, HostedStoreStatus Status) {
    public bool IsReady => Status.IsReady;
}

public interface IHostedStoreReadiness {
    public Option<string> Key { get; }

    public HostedStoreStatus Status { get; }

    public HostedStoreReadiness Snapshot();
}

// --- [TELEMETRY] -----------------------------------------------------------------------

file readonly record struct CacheLevels(bool Memory, bool Distributed, bool Backplane) {
    internal CacheLevels Combined(CacheLevels other) => new(Memory || other.Memory, Distributed || other.Distributed, Backplane || other.Backplane);
}

file sealed record TelemetryPlan(Seq<string> TraceSources = default, Seq<string> Meters = default, bool Postgres = false,
    bool Redis = false, Option<CacheLevels> CacheTraces = default, Option<CacheLevels> CacheMetrics = default) {
    internal TelemetryPlan Combined(TelemetryPlan other)
        => new((TraceSources + other.TraceSources).Distinct().Strict(), (Meters + other.Meters).Distinct().Strict(),
            Postgres || other.Postgres, Redis || other.Redis, Levels(CacheTraces, other.CacheTraces), Levels(CacheMetrics, other.CacheMetrics));

    private static Option<CacheLevels> Levels(Option<CacheLevels> left, Option<CacheLevels> right)
        => left.Match(Some: first => Some(right.Fold(first, static (basis, additional) => basis.Combined(additional))), None: () => right);
}

file sealed record HostedProvider(Func<IServiceProvider, Option<CacheTiers>, StoreAddress> Bind, TelemetryPlan Telemetry);

file sealed class TelemetryRegistry {
    private TelemetryPlan _plan = new();

    internal static TelemetryRegistry For(IServiceCollection services)
        => services.Select(static descriptor => descriptor.ImplementationInstance).OfType<TelemetryRegistry>().FirstOrDefault() ?? Create(services);

    private static TelemetryRegistry Create(IServiceCollection services) {
        TelemetryRegistry created = new();
        _ = services
            .AddSingleton(created)
            .ConfigureOpenTelemetryTracerProvider((_, builder) => created.ConfigureTracing(builder))
            .ConfigureOpenTelemetryMeterProvider((_, builder) => created.ConfigureMetrics(builder));
        return created;
    }

    internal void Register(IServiceCollection services, string executionSource, TelemetryPlan plan) {
        _ = plan.Redis && !_plan.Redis
            ? services.ConfigureOpenTelemetryTracerProvider(static builder => builder.AddRedisInstrumentation())
            : services;
        _plan = _plan.Combined(plan with { TraceSources = plan.TraceSources.Add(executionSource) });
    }

    private void ConfigureTracing(TracerProviderBuilder builder) {
        _ = builder.AddSource([.. _plan.TraceSources]);
        _ = _plan.Postgres ? builder.AddNpgsql() : builder;
        _ = _plan.CacheTraces.Iter(levels => builder.AddFusionCacheInstrumentation(options => {
            options.IncludeMemoryLevel = levels.Memory;
            options.IncludeDistributedLevel = levels.Distributed;
            options.IncludeBackplane = levels.Backplane;
        }));
    }

    private void ConfigureMetrics(MeterProviderBuilder builder) {
        _ = builder.AddMeter([.. _plan.Meters]);
        _ = _plan.Postgres ? builder.AddNpgsqlInstrumentation() : builder;
        _ = _plan.CacheMetrics.Iter(levels => builder.AddFusionCacheInstrumentation(options => {
            options.IncludeMemoryLevel = levels.Memory;
            options.IncludeDistributedLevel = levels.Distributed;
            options.IncludeBackplane = levels.Backplane;
        }));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoreHost(Option<string> key, IO<(Store Store, Option<CacheTiers> Tiers)> open) : IAsyncDisposable {
    private readonly Lock _gate = new();
    private readonly CancellationTokenSource _lifetime = new();
    private HostedStoreStatus _status = new HostedStoreStatus.Pending();
    private Option<Store> _store;
    private Option<CacheTiers> _tiers;
    private readonly Microsoft.VisualStudio.Threading.AsyncManualResetEvent _started = new(initialState: true);
    private readonly Microsoft.VisualStudio.Threading.AsyncManualResetEvent _cancelled = new();
    private Task? _cancel;
    private Task? _teardown;
    private bool _capturedByContainer;

    internal HostedStoreStatus Status {
        get {
            lock (_gate)
                return _status;
        }
    }

    internal Store ResolveStore() {
        lock (_gate) {
            if (_status is HostedStoreStatus.Ready && _store.ValueUnsafe() is { } ready) {
                _capturedByContainer = true;
                return ready;
            }

            throw Fault.Of(StorageReason.Unavailable, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException();
        }
    }

    internal HybridCache ResolveHybridCache() {
        lock (_gate) {
            return _status is HostedStoreStatus.Ready && _tiers.ValueUnsafe() is { } ready
                ? ready.Hybrid
                : throw Fault.Of(StorageReason.Unavailable, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException();
        }
    }

    internal Task StartingAsync(CancellationToken cancellationToken) {
        lock (_gate) {
            if (_status is not HostedStoreStatus.Pending)
                return Task.FromException(Fault.Of(StorageReason.Invalid, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException());

            _status = new HostedStoreStatus.Starting();
            _started.Reset();
            return OpenAsync(cancellationToken);
        }
    }

    private async Task OpenAsync(CancellationToken cancellationToken) {
        CancellationTokenSource? linked = null;
        try {
            linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, _lifetime.Token);
            (Store store, Option<CacheTiers> tiers) = await open.RunAsync(linked.Token).ConfigureAwait(false);
            bool publish;
            lock (_gate) {
                publish = _status is HostedStoreStatus.Starting && _teardown is null;
                if (publish) {
                    _store = Some(store);
                    _tiers = tiers;
                    _status = new HostedStoreStatus.Ready();
                }
            }

            if (!publish)
                _ = await DisposeOpenedAsync(Some(store), tiers, containerOwnsStore: false).ConfigureAwait(false);
        } catch (Exception thrown) {
            Error cause = thrown is ErrorException raised ? raised.ToError() : Error.New(thrown);
            lock (_gate) {
                if (_status is HostedStoreStatus.Starting)
                    _status = new HostedStoreStatus.Failed(cause);
            }

            throw;
        } finally {
            linked?.Dispose();
            _started.Set();
        }
    }

    private async Task CancelAsync() {
        try {
            await _lifetime.CancelAsync().ConfigureAwait(false);
        } finally {
            _cancelled.Set();
        }
    }

    internal Task WithdrawAsync() {
        lock (_gate) {
            if (_status is HostedStoreStatus.Pending or HostedStoreStatus.Starting or HostedStoreStatus.Ready)
                _status = new HostedStoreStatus.Stopping();

            return _teardown ?? (_cancel ??= CancelAsync());
        }
    }

    internal Task TeardownAsync() {
        lock (_gate) {
            if (_teardown is { } existing)
                return existing;

            if (_status is not HostedStoreStatus.Stopped)
                _status = new HostedStoreStatus.Stopping();
            Option<Store> store = _store;
            Option<CacheTiers> tiers = _tiers;
            bool containerOwnsStore = _capturedByContainer;
            _cancel ??= CancelAsync();
            _store = None;
            _tiers = None;
            _teardown = CompleteTeardownAsync(store, tiers, containerOwnsStore);
            return _teardown;
        }
    }

    private async Task CompleteTeardownAsync(Option<Store> store, Option<CacheTiers> tiers, bool containerOwnsStore) {
        try {
            await Task.WhenAll(_cancelled.WaitAsync(CancellationToken.None), _started.WaitAsync(CancellationToken.None)).ConfigureAwait(false);
            _ = await DisposeOpenedAsync(store, tiers, containerOwnsStore).ConfigureAwait(false);
        } finally {
            _lifetime.Dispose();
            lock (_gate)
                _status = new HostedStoreStatus.Stopped();
        }
    }

    private static ValueTask<Unit> DisposeOpenedAsync(Option<Store> store, Option<CacheTiers> tiers, bool containerOwnsStore)
        => when(!containerOwnsStore,
                store.Match(Some: static owned => IO.liftVAsync(() => owned.DisposeAsync().ToUnit()), None: static () => unitIO))
            .As()
            .Ensuring(tiers.Traverse(static owned => IO.liftVAsync(() => owned.DisposeAsync().ToUnit())).As())
            .RunAsync(CancellationToken.None);

    public ValueTask DisposeAsync() => new(TeardownAsync());
}

file sealed class HostedStoreBinding(Option<string> key, StoreHost host) : IHostedLifecycleService, IHostedStoreReadiness {
    public Option<string> Key => key;

    public HostedStoreStatus Status => host.Status;

    public HostedStoreReadiness Snapshot() => new(key, host.Status);

    public Task StartingAsync(CancellationToken cancellationToken) => host.StartingAsync(cancellationToken);

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StartedAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppingAsync(CancellationToken cancellationToken) => host.WithdrawAsync();

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    public Task StoppedAsync(CancellationToken cancellationToken) => host.TeardownAsync();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class StoreHosting {
    private static readonly ActivitySource s_source = new(typeof(Store).Namespace ?? nameof(Store), typeof(Store).Assembly.GetName().Version?.ToString());
    private static readonly Marten.Services.OpenTelemetryOptions s_marten = new();

    extension(IServiceProvider provider) {
        public Seq<HostedStoreReadiness> GetHostedStoreReadiness()
            => toSeq(provider.GetServices<HostedStoreBinding>().Select(static entry => entry.Snapshot())).Strict();
    }

    extension(IServiceCollection services) {
        public IServiceCollection AddStore(StoreAddress address, Option<string> key = default, Option<ExecutionPolicy> policy = default)
            => services.Register(address, key, policy, exposeHybrid: false);

        public IServiceCollection AddTieredCache(TieredCacheAddress address, Option<ExecutionPolicy> policy = default, Option<string> key = default) {
            string name = key.IfNone(address.Name);
            _ = Fault.Unless(!string.IsNullOrWhiteSpace(name), StorageReason.Invalid, (Address: address.Name, Key: key)).ThrowIfFail();
            return services.Register(address, Some(name), policy, exposeHybrid: true);
        }

        public IServiceCollection AddDefaultTieredCache(TieredCacheAddress address, Option<ExecutionPolicy> policy = default)
            => services.Register(address, key: None, policy, exposeHybrid: true);

        private IServiceCollection Register(StoreAddress address, Option<string> key, Option<ExecutionPolicy> policy, bool exposeHybrid) {
            string? name = key.ValueUnsafe();
            _ = Fault.Unless(!services.Any(descriptor => descriptor.ServiceType == typeof(Store) && Equals(descriptor.ServiceKey, name)),
                StorageReason.Taken, (Service: typeof(Store), Key: key)).ThrowIfFail();
            if (exposeHybrid) {
                _ = Fault.Unless(!services.Any(descriptor => descriptor.ServiceType == typeof(HybridCache) && Equals(descriptor.ServiceKey, name)),
                    StorageReason.Taken, (Service: typeof(HybridCache), Key: key)).ThrowIfFail();
            }

            object registration = new();
            object bindingKey = new();
            ExecutionPolicy execution = policy.Fold(new ExecutionPolicy(Trace: s_source), static (seed, stated) => stated with { Trace = stated.Trace || seed.Trace });
            static Option<CacheLevels> CacheSignal(ValkeyAddress address)
                => address.Mode is ValkeyMode.Cache ? Some(new CacheLevels(Memory: false, Distributed: true, Backplane: false)) : None;

            HostedProvider descriptor = address switch {
                PostgresAddress postgres => new HostedProvider(
                    (provider, _) => postgres with { Loggers = Optional(provider.GetService<ILoggerFactory>()) },
                    new TelemetryPlan([s_marten.ActivitySource.Name], [s_marten.Meter.Name], Postgres: true)),
                IClickHouseHostedAddress clickHouse => new HostedProvider(
                    (provider, _) => clickHouse.WithLoggers(Optional(provider.GetService<ILoggerFactory>())),
                    new TelemetryPlan(TraceSources: [clickHouse.ActivitySourceName])),
                ValkeyAddress valkey => new HostedProvider(
                    (provider, _) => valkey with {
                        Loggers = Optional(provider.GetService<ILoggerFactory>()),
                        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
                    },
                    new TelemetryPlan(
                        Redis: true,
                        CacheTraces: CacheSignal(valkey),
                        CacheMetrics: CacheSignal(valkey))),
                TieredCacheAddress tiered => new HostedProvider(
                    (provider, shared) => tiered with {
                        Shared = shared,
                        Loggers = Optional(provider.GetService<ILoggerFactory>()),
                        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
                    },
                    new TelemetryPlan(
                        Redis: tiered.Distributed.IsSome || tiered.Invalidation.IsSome,
                        CacheTraces: new CacheLevels(Memory: false, Distributed: true, tiered.Invalidation.IsSome),
                        CacheMetrics: new CacheLevels(Memory: true, tiered.Distributed.IsSome, tiered.Invalidation.IsSome))),
                _ => new HostedProvider((_, _) => address, new TelemetryPlan()),
            };
            TelemetryRegistry.For(services).Register(services, execution.Trace.IfNone(s_source).Name, descriptor.Telemetry);

            _ = services
                .AddKeyedSingleton(registration, (provider, _) => {
                    IO<Instant> now = IO.lift(provider.GetRequiredService<TimeProvider>().GetCurrentInstant);
                    IO<(Store Store, Option<CacheTiers> Tiers)> open = exposeHybrid && address is TieredCacheAddress
                        ? CacheTiers.Open((TieredCacheAddress)descriptor.Bind(provider, None))
                            .MapFail(ValkeyConnection.Faulted)
                            .Transferring(tiers => descriptor.Bind(provider, Some(tiers)).Open(now, execution).Map(store => (store, Some(tiers))))
                        : descriptor.Bind(provider, None).Open(now, execution).Map(static store => (store, Option<CacheTiers>.None));
                    return new StoreHost(key, open);
                })
                .AddKeyedSingleton(bindingKey, (provider, _) => new HostedStoreBinding(key, provider.GetRequiredKeyedService<StoreHost>(registration)))
                .AddSingleton<IHostedService>(provider => provider.GetRequiredKeyedService<HostedStoreBinding>(bindingKey))
                .AddKeyedSingleton<IHostedStoreReadiness>(name, (provider, _) => provider.GetRequiredKeyedService<HostedStoreBinding>(bindingKey))
                .AddSingleton(provider => provider.GetRequiredKeyedService<HostedStoreBinding>(bindingKey))
                .AddKeyedSingleton(name, (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).ResolveStore());

            if (exposeHybrid)
                _ = services.AddKeyedSingleton(name, (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).ResolveHybridCache());

            return services;
        }
    }
}
