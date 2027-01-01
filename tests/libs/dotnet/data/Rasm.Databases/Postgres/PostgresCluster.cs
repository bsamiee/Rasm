using System.Data.Common;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Configurations;
using DotNet.Testcontainers.Containers;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Databases.Postgres;
using Rasm.Storage.Records;
using Rasm.Testing.Containers;
using Testcontainers.PostgreSql;
using Testcontainers.Xunit;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Databases.Tests.Postgres;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class PostgresFixture : ICollectionFixture<PostgresCluster>;

public sealed class PostgresCluster : PostgresServer {
    private sealed class Replica(IMessageSink sink, PostgresCluster cluster) : PostgresServer(sink) {
        protected override PostgreSqlBuilder Configure()
            => Node.DependsOn(cluster.Container)
                .WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
                .WithEntrypoint("bash", "-ec", $"""
                    install -d -m 0700 -o postgres -g postgres "$PGDATA"
                    gosu postgres pg_basebackup -h {cluster.Container.IpAddress} -U "$POSTGRES_USER" -D "$PGDATA" -R -X stream -c fast
                    exec docker-entrypoint.sh postgres -c hot_standby_feedback=on "$@"
                    """, "--");
    }

    private sealed class Pooler(IMessageSink sink, PostgresCluster cluster) : ContainerFixture<ContainerBuilder, IContainer>(sink) {
        protected override ContainerBuilder Configure()
            => new ContainerBuilder(ContainerImages.Pinned("pgbouncer"))
                .DependsOn(cluster.Container)
                .WithPortBinding(PostgreSqlBuilder.PostgreSqlPort, assignRandomHostPort: true)
                .WithEnvironment("DB_HOST", cluster.Container.IpAddress)
                .WithEnvironment("DB_USER", PostgreSqlBuilder.DefaultUsername)
                .WithEnvironment("DB_PASSWORD", PostgreSqlBuilder.DefaultPassword)
                .WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
                .WithEnvironment("PGCONNECT_TIMEOUT", "5")
                .WithEnvironment("AUTH_TYPE", "scram-sha-256")
                .WithEnvironment("POOL_MODE", "transaction")
                .WithWaitStrategy(Wait.ForUnixContainer().UntilCommandIsCompleted(
                    ["psql", "-w", "-h", "127.0.0.1", "-U", PostgreSqlBuilder.DefaultUsername, "-d", PostgreSqlBuilder.DefaultDatabase, "-c", "SELECT 1"],
                    waitStrategyModifier: static strategy => strategy.WithTimeout(TimeSpan.FromMinutes(1))));
    }

    private static PostgreSqlBuilder Node
        => Pinned.WithCommand(new OverwriteEnumerable<string>([.. Settings, "-c", "wal_level=logical", "-c", "max_prepared_transactions=8"]));

    private readonly Pooler _pool;

    internal static Instant Start { get; } = Instant.FromUtc(2026, 1, 1, 0, 0);
    internal static IO<Instant> Now { get; } = IO.pure(Start);

    internal PostgresServer Standby { get; }

    public PostgresCluster(IMessageSink sink) : base(sink) {
        Standby = new Replica(sink, this);
        _pool = new Pooler(sink, this);
    }

    protected override PostgreSqlBuilder Configure()
        => Node.WithResourceMapping("echo 'host replication all all scram-sha-256' >> \"$PGDATA/pg_hba.conf\"\n"u8.ToArray(),
                FilePath.Of("/docker-entrypoint-initdb.d/replication.sh"));

    protected override async ValueTask InitializeAsync() {
        await base.InitializeAsync();
        await Task.WhenAll(new IAsyncLifetime[] { Standby, _pool }.Select(static node => node.InitializeAsync().AsTask()));
    }

    internal async Task<(string Direct, PostgresAddress Address)> DatabaseAsync(Option<StoreSchema> schema = default) {
        string direct = await CreateDatabaseAsync(TestContext.Current.CancellationToken);
        return (direct, new PostgresAddress(new PostgresConnections(direct)) { Schema = schema, ServerClock = false });
    }

    internal async Task<(string Direct, PostgresAddress Address)> ReplicatedAsync(Option<StoreSchema> schema = default) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await DatabaseAsync(schema);
        await using DbCommand position = CreateCommand("SELECT pg_current_wal_insert_lsn()");
        NpgsqlLogSequenceNumber created = Assert.IsType<NpgsqlLogSequenceNumber>(await position.ExecuteScalarAsync(token));
        await using DbCommand catchUp = Standby.CreateCommand($"WAIT FOR LSN '{created}' WITH (TIMEOUT '10s')");
        _ = await catchUp.ExecuteNonQueryAsync(token);
        return (direct, address with { Connections = Routes(direct) });
    }

    internal PostgresConnections Routes(string direct) {
        NpgsqlConnectionStringBuilder pooled = new(direct) {
            Host = _pool.Container.Hostname, Port = _pool.Container.GetMappedPublicPort(PostgreSqlBuilder.PostgreSqlPort),
        };
        string read = new NpgsqlConnectionStringBuilder(Standby.ConnectionString) {
            Database = pooled.Database,
        }.ConnectionString;
        return new PostgresConnections(direct, Some<PostgresSource>(pooled.ConnectionString), Some<PostgresSource>(read));
    }

    internal async Task<T> WithPausedReplayAsync<T>(Func<Task<T>> run, CancellationToken token) {
        await using DbCommand pause = Standby.CreateCommand("SELECT pg_wal_replay_pause()");
        await using DbCommand resume = Standby.CreateCommand("SELECT pg_wal_replay_resume()");
        try {
            _ = await pause.ExecuteNonQueryAsync(token);
            await WaitStrategy.WaitUntilAsync(async () => {
                await using DbCommand state = Standby.CreateCommand("SELECT pg_get_wal_replay_pause_state() = 'paused'");
                return await state.ExecuteScalarAsync(token) is true;
            }, TimeSpan.FromMilliseconds(25), TimeSpan.FromSeconds(10), ct: token);
            return await run();
        } finally {
            _ = await resume.ExecuteNonQueryAsync(CancellationToken.None);
        }
    }

    protected override async ValueTask DisposeAsyncCore() {
        await Task.WhenAll(new IAsyncDisposable[] { Standby, _pool }.Select(static node => node.DisposeAsync().AsTask()));
        await base.DisposeAsyncCore();
    }
}
