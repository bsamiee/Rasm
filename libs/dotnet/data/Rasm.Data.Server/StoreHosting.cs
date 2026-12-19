using System.Diagnostics;
using System.Runtime.ExceptionServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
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
    Option<string> Key { get; }

    HostedStoreStatus Status { get; }

    HostedStoreReadiness Snapshot();
}

// --- [TELEMETRY] -----------------------------------------------------------------------

file sealed record TelemetryContribution(
    Seq<string> TraceSources = default,
    Seq<string> Meters = default,
    bool NpgsqlTracing = false,
    bool NpgsqlMetrics = false,
    bool RedisTracing = false,
    bool FusionTracing = false,
    bool FusionTraceMemory = false,
    bool FusionTraceDistributed = false,
    bool FusionTraceBackplane = false,
    bool FusionMetrics = false,
    bool FusionMetricMemory = false,
    bool FusionMetricDistributed = false,
    bool FusionMetricBackplane = false);

file sealed record HostedProvider(Func<IServiceProvider, Option<CacheTiers>, StoreAddress> Bind, TelemetryContribution Telemetry);

file sealed record HostedStoreEntry(IHostedStoreReadiness Readiness);

file sealed class TelemetryRegistry {
    private readonly System.Collections.Generic.HashSet<string> _sources = new(StringComparer.Ordinal);
    private readonly System.Collections.Generic.HashSet<string> _meters = new(StringComparer.Ordinal);
    private bool _npgsqlTracing;
    private bool _npgsqlMetrics;
    private bool _redisTracing;
    private bool _fusionTracing;
    private bool _fusionTraceMemory;
    private bool _fusionTraceDistributed;
    private bool _fusionTraceBackplane;
    private bool _fusionMetrics;
    private bool _fusionMetricMemory;
    private bool _fusionMetricDistributed;
    private bool _fusionMetricBackplane;

    internal static TelemetryRegistry For(IServiceCollection services) {
        for (int index = 0; index < services.Count; index++) {
            if (services[index] is { ServiceType: var type, ImplementationInstance: TelemetryRegistry existing } && type == typeof(TelemetryRegistry))
                return existing;
        }

        TelemetryRegistry created = new();
        _ = services
            .AddSingleton(created)
            .ConfigureOpenTelemetryTracerProvider((_, builder) => created.ConfigureTracing(builder))
            .ConfigureOpenTelemetryMeterProvider((_, builder) => created.ConfigureMetrics(builder));
        return created;
    }

    internal void Register(IServiceCollection services, string executionSource, TelemetryContribution plan) {
        _ = _sources.Add(executionSource);
        foreach (string source in plan.TraceSources)
            _ = _sources.Add(source);
        foreach (string meter in plan.Meters)
            _ = _meters.Add(meter);
        _npgsqlTracing |= plan.NpgsqlTracing;
        _npgsqlMetrics |= plan.NpgsqlMetrics;
        _fusionTracing |= plan.FusionTracing;
        _fusionTraceMemory |= plan.FusionTraceMemory;
        _fusionTraceDistributed |= plan.FusionTraceDistributed;
        _fusionTraceBackplane |= plan.FusionTraceBackplane;
        _fusionMetrics |= plan.FusionMetrics;
        _fusionMetricMemory |= plan.FusionMetricMemory;
        _fusionMetricDistributed |= plan.FusionMetricDistributed;
        _fusionMetricBackplane |= plan.FusionMetricBackplane;
        if (plan.RedisTracing && !_redisTracing) {
            _redisTracing = true;
            _ = services.ConfigureOpenTelemetryTracerProvider(static builder => builder.AddRedisInstrumentation());
        }
    }

    private void ConfigureTracing(TracerProviderBuilder builder) {
        foreach (string source in _sources)
            _ = builder.AddSource(source);
        if (_npgsqlTracing)
            _ = builder.AddNpgsql();
        if (_fusionTracing) {
            _ = builder.AddFusionCacheInstrumentation(options => {
                options.IncludeMemoryLevel = _fusionTraceMemory;
                options.IncludeDistributedLevel = _fusionTraceDistributed;
                options.IncludeBackplane = _fusionTraceBackplane;
            });
        }
    }

    private void ConfigureMetrics(MeterProviderBuilder builder) {
        foreach (string meter in _meters)
            _ = builder.AddMeter(meter);
        if (_npgsqlMetrics)
            _ = builder.AddNpgsqlInstrumentation();
        if (_fusionMetrics) {
            _ = builder.AddFusionCacheInstrumentation(options => {
                options.IncludeMemoryLevel = _fusionMetricMemory;
                options.IncludeDistributedLevel = _fusionMetricDistributed;
                options.IncludeBackplane = _fusionMetricBackplane;
            });
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoreHost(Option<string> key, IO<(Store Store, Option<CacheTiers> Tiers)> open) : IAsyncDisposable {
    private readonly Lock _gate = new();
    private readonly CancellationTokenSource _lifetime = new();
    private HostedStoreStatus _status = new HostedStoreStatus.Pending();
    private Option<Store> _store;
    private Option<CacheTiers> _tiers;
    private Task? _starting;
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

            throw Fault.Of(DataReason.Unavailable, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException();
        }
    }

    internal HybridCache ResolveHybridCache() {
        lock (_gate) {
            if (_status is HostedStoreStatus.Ready && _tiers.ValueUnsafe() is { } ready)
                return ready.Hybrid;

            throw Fault.Of(DataReason.Unavailable, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException();
        }
    }

    internal Task StartingAsync(CancellationToken cancellationToken) {
        Task starting;
        lock (_gate) {
            if (_status is not HostedStoreStatus.Pending)
                return Task.FromException(Fault.Of(DataReason.Invalid, (Host: typeof(StoreHost), Key: key, Status: _status)).ToException());
            _status = new HostedStoreStatus.Starting();
            starting = OpenAsync(cancellationToken);
            _starting = starting;
        }

        return starting;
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
                await DisposeOpenedAsync(Some(store), tiers, containerOwnsStore: false).ConfigureAwait(false);
        } catch (Exception thrown) {
            Error cause = thrown is ErrorException raised ? raised.ToError() : Error.New(thrown);
            lock (_gate) {
                if (_status is HostedStoreStatus.Starting)
                    _status = new HostedStoreStatus.Failed(cause);
            }

            throw;
        } finally {
            linked?.Dispose();
        }
    }

    internal Task WithdrawAsync() {
        Task cancel;
        lock (_gate) {
            if (_status is HostedStoreStatus.Pending or HostedStoreStatus.Starting or HostedStoreStatus.Ready)
                _status = new HostedStoreStatus.Stopping();
            if (_teardown is { } existing)
                return existing;
            cancel = _cancel ??= _lifetime.CancelAsync();
        }

        return cancel;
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
            Task? inFlight = _starting;
            Task cancel = _cancel ??= _lifetime.CancelAsync();
            _store = None;
            _tiers = None;
            _teardown = CompleteTeardownAsync(cancel, inFlight, store, tiers, containerOwnsStore);
            return _teardown;
        }
    }

    private async Task CompleteTeardownAsync(Task cancel, Task? inFlight, Option<Store> store, Option<CacheTiers> tiers, bool containerOwnsStore) {
        try {
            await cancel.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            if (inFlight is not null)
                await inFlight.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            await DisposeOpenedAsync(store, tiers, containerOwnsStore).ConfigureAwait(false);
        } finally {
            _lifetime.Dispose();
            lock (_gate)
                _status = new HostedStoreStatus.Stopped();
        }
    }

    private static async Task DisposeOpenedAsync(Option<Store> store, Option<CacheTiers> tiers, bool containerOwnsStore) {
        Exception? firstError = null;
        if (!containerOwnsStore && store.ValueUnsafe() is { } ownedStore) {
            try {
                await ownedStore.DisposeAsync().ConfigureAwait(false);
            } catch (Exception thrown) {
                firstError = thrown;
            }
        }

        if (tiers.ValueUnsafe() is { } ownedTiers) {
            try {
                await ownedTiers.DisposeAsync().ConfigureAwait(false);
            } catch (Exception thrown) {
                firstError ??= thrown;
            }
        }

        if (firstError is not null)
            ExceptionDispatchInfo.Capture(firstError).Throw();
    }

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
            => toSeq(provider.GetServices<HostedStoreEntry>().Select(static entry => entry.Readiness.Snapshot())).Strict();
    }

    extension(IServiceCollection services) {
        public IServiceCollection AddStore(StoreAddress address, Option<string> key = default, Option<ExecutionPolicy> policy = default)
            => services.Register(address, key, policy, exposeHybrid: false);

        public IServiceCollection AddTieredCache(TieredCacheAddress address, Option<ExecutionPolicy> policy = default, Option<string> key = default) {
            string name = key.IfNone(address.Name);
            _ = Fault.Unless(!string.IsNullOrWhiteSpace(name), DataReason.Invalid, (Address: address.Name, Key: key)).ThrowIfFail();
            return services.Register(address, Some(name), policy, exposeHybrid: true);
        }

        public IServiceCollection AddDefaultTieredCache(TieredCacheAddress address, Option<ExecutionPolicy> policy = default)
            => services.Register(address, key: None, policy, exposeHybrid: true);

        private IServiceCollection Register(StoreAddress address, Option<string> key, Option<ExecutionPolicy> policy, bool exposeHybrid) {
            string? name = key.ValueUnsafe();
            _ = Fault.Unless(!services.Any(descriptor => descriptor.ServiceType == typeof(Store) && Equals(descriptor.ServiceKey, name)),
                DataReason.Taken, (Service: typeof(Store), Key: key)).ThrowIfFail();
            if (exposeHybrid) {
                _ = Fault.Unless(!services.Any(descriptor => descriptor.ServiceType == typeof(HybridCache) && Equals(descriptor.ServiceKey, name)),
                    DataReason.Taken, (Service: typeof(HybridCache), Key: key)).ThrowIfFail();
            }

            object registration = new();
            object bindingKey = new();
            ExecutionPolicy execution = policy.Fold(new ExecutionPolicy(Trace: s_source), static (seed, stated) => stated with { Trace = stated.Trace || seed.Trace });
            HostedProvider descriptor = address switch {
                PostgresAddress postgres => new HostedProvider(
                    (provider, _) => postgres with { Loggers = Optional(provider.GetService<ILoggerFactory>()) },
                    new TelemetryContribution(
                        TraceSources: [s_marten.ActivitySource.Name],
                        Meters: [s_marten.Meter.Name],
                        NpgsqlTracing: true,
                        NpgsqlMetrics: true)),
                IClickHouseHostedAddress clickHouse => new HostedProvider(
                    (provider, _) => clickHouse.WithLoggers(Optional(provider.GetService<ILoggerFactory>())),
                    new TelemetryContribution(TraceSources: [clickHouse.ActivitySourceName])),
                ValkeyAddress { Mode: ValkeyMode.Cache } valkey => new HostedProvider(
                    (provider, _) => valkey with {
                        Loggers = Optional(provider.GetService<ILoggerFactory>()),
                        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
                    },
                    new TelemetryContribution(
                        RedisTracing: true,
                        FusionTracing: true,
                        FusionTraceDistributed: true,
                        FusionMetrics: true,
                        FusionMetricDistributed: true)),
                ValkeyAddress valkey => new HostedProvider(
                    (provider, _) => valkey with {
                        Loggers = Optional(provider.GetService<ILoggerFactory>()),
                        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
                    },
                    new TelemetryContribution(RedisTracing: true)),
                TieredCacheAddress tiered => new HostedProvider(
                    (provider, shared) => tiered with {
                        Shared = shared,
                        Loggers = Optional(provider.GetService<ILoggerFactory>()),
                        Tracing = Optional(provider.GetService<StackExchangeRedisInstrumentation>()),
                    },
                    new TelemetryContribution(
                        RedisTracing: tiered.Distributed.IsSome || tiered.Invalidation.IsSome,
                        FusionTracing: true,
                        FusionTraceDistributed: true,
                        FusionTraceBackplane: tiered.Invalidation.IsSome,
                        FusionMetrics: true,
                        FusionMetricMemory: true,
                        FusionMetricDistributed: tiered.Distributed.IsSome,
                        FusionMetricBackplane: tiered.Invalidation.IsSome)),
                _ => new HostedProvider((_, _) => address, new TelemetryContribution()),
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
                .AddSingleton(provider => new HostedStoreEntry(provider.GetRequiredKeyedService<HostedStoreBinding>(bindingKey)))
                .AddKeyedSingleton<Store>(name, (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).ResolveStore());

            if (exposeHybrid)
                _ = services.AddKeyedSingleton<HybridCache>(name, (provider, _) => provider.GetRequiredKeyedService<StoreHost>(registration).ResolveHybridCache());

            return services;
        }
    }
}
