using Microsoft.Extensions.Logging;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Documents;
using StackExchange.Redis;
using StackExchange.Redis.Availability;
using StackExchange.Redis.KeyspaceIsolation;

namespace Rasm.Data.Server.Caching;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ValkeyMode {
    public sealed record Cache(Option<CacheEntryPolicy> DefaultPolicy = default) : ValkeyMode;

    public sealed record DurableKeyValue : ValkeyMode;
}

public sealed record ValkeyAddress(string Configuration, ValkeyMode Mode, string KeyPrefix = "") : StoreAddress {
    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => (from options in IO.lift(() => ConfigurationOptions.Parse(Configuration).Apply(static parsed => parsed.AllowAdmin = true))
            from connection in useAsync(ValkeyConnection.Open(options, Telemetry))
            from policies in toSeq(connection.Multiplexer.GetServers())
                .Filter(static server => server is { IsConnected: true, IsReplica: false })
                .Traverse(static server => IO
                    .liftAsync(() => server.InfoAsync("memory"))
                    .Map(static sections => toSeq(sections.SelectMany(static section => section)).Find(static entry => entry.Key is "maxmemory_policy").Map(static entry => entry.Value))
                    | @catch(
                        static error => error.Exception.Exists(static thrown => new FaultContext(thrown).ErrorKind is RedisErrorKind.NoPermission or RedisErrorKind.UnknownCommand),
                        static _ => IO.pure(Option<string>.None)))
                .As()
            from accepted in IO.lift(Fault.Unless(
                policies.Somes().ForAll(policy => Mode switch {
                    ValkeyMode.Cache => policy is not "noeviction",
                    ValkeyMode.DurableKeyValue => policy is "noeviction",
                }),
                DataReason.Invalid,
                (Mode, Policies: policies.Somes())))
            let database = connection.Multiplexer.GetDatabase().WithKeyPrefix(KeyPrefix)
            select (StoreInterpreter)new ValkeyInterpreter(now, this, connection, database, new CommandScope.Direct(database)))
            .BracketFail()
            .MapFail(ValkeyInterpreter.Faulted);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyConnection(ConnectionMultiplexer multiplexer, Option<IDisposable> traced) : IAsyncDisposable {
    internal ConnectionMultiplexer Multiplexer => multiplexer;

    internal static IO<ValkeyConnection> Open(ConfigurationOptions options, Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> telemetry)
        => IO.liftAsync(() => ConnectionMultiplexer.ConnectAsync(options.Apply(held => held.LoggerFactory = telemetry.Map(static stated => stated.Loggers).ValueUnsafe())))
            .Map(connection => new ValkeyConnection(connection, telemetry.Map(stated => stated.Tracing.AddConnection(connection))));

    public ValueTask DisposeAsync() => traced.Iter(static held => held.Dispose()).Return(multiplexer.DisposeAsync);
}
