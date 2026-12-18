using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Configurations;
using DotNet.Testcontainers.Containers;
using DotNet.Testcontainers.Networks;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Rasm.Data.Records;
using Rasm.Data.Server.Postgres;
using Testcontainers.PostgreSql;
using Xunit;

namespace Rasm.Data.Server.Tests;

[CollectionDefinition]
public sealed class PostgresFixture : ICollectionFixture<PostgresCluster>;

public sealed class PostgresCluster : IAsyncLifetime {
    private const string Primary = "primary";
    private readonly INetwork _network = new NetworkBuilder().Build();
    private readonly PostgreSqlContainer _primary;
    private readonly PostgreSqlContainer _standby;
    private readonly IContainer _pool;

    public PostgresCluster() {
        PostgreSqlBuilder node = new PostgreSqlBuilder("ghcr.io/bsamiee/zirbana-postgres:19@sha256:ef92f6a2cb50e2e064a2485846db9f3fbb5a73161fe86a287f1841d8aaf94d45")
            .WithNetwork(_network)
            .WithCommand(new OverwriteEnumerable<string>([
                "-c", "listen_addresses=*", "-c", "wal_level=logical",
                "-c", "max_prepared_transactions=8", "-c", "max_parallel_maintenance_workers=0",
                "-c", "shared_preload_libraries=pg_textsearch",
            ]));
        _primary = node.WithNetworkAliases(Primary)
            .WithResourceMapping("echo 'host replication all all scram-sha-256' >> \"$PGDATA/pg_hba.conf\"\n"u8.ToArray(),
                FilePath.Of("/docker-entrypoint-initdb.d/replication.sh"))
            .Build();
        _standby = node.WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
            .WithEntrypoint("bash", "-ec", $"""
                install -d -m 0700 -o postgres -g postgres "$PGDATA"
                gosu postgres pg_basebackup -h {Primary} -U "$POSTGRES_USER" -D "$PGDATA" -R -X stream -c fast
                exec docker-entrypoint.sh postgres -c hot_standby_feedback=on "$@"
                """, "--").Build();
        _pool = new ContainerBuilder("edoburu/pgbouncer:v1.26.2-p0@sha256:001ba8507c02529935f25116d7ca678b95a1112c7b1d8b682f6d986b8c76f28c")
            .WithNetwork(_network)
            .WithPortBinding(PostgreSqlBuilder.PostgreSqlPort, assignRandomHostPort: true)
            .WithEnvironment("DB_HOST", Primary)
            .WithEnvironment("DB_USER", PostgreSqlBuilder.DefaultUsername)
            .WithEnvironment("DB_PASSWORD", PostgreSqlBuilder.DefaultPassword)
            .WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
            .WithEnvironment("PGCONNECT_TIMEOUT", "5")
            .WithEnvironment("AUTH_TYPE", "scram-sha-256")
            .WithEnvironment("POOL_MODE", "transaction")
            .WithWaitStrategy(Wait.ForUnixContainer().UntilCommandIsCompleted(
                ["psql", "-w", "-h", "127.0.0.1", "-U", PostgreSqlBuilder.DefaultUsername, "-d", PostgreSqlBuilder.DefaultDatabase, "-c", "SELECT 1"],
                waitStrategyModifier: static strategy => strategy.WithTimeout(TimeSpan.FromMinutes(1))))
            .Build();
    }

    public static IO<Instant> Now { get; } = IO.lift(TimeProvider.System.GetCurrentInstant);

    public string Standby => _standby.GetConnectionString();

    public async ValueTask InitializeAsync() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await _primary.StartAsync(token);
        await Task.WhenAll(_standby.StartAsync(token), _pool.StartAsync(token));
    }

    public async Task<(string Direct, PostgresAddress Address)> DatabaseAsync(CancellationToken token, Option<StoreSchema> schema = default) {
        string name = $"test_{Guid.NewGuid():N}";
        string primary = _primary.GetConnectionString();
        await using NpgsqlDataSource admin = NpgsqlDataSource.Create(primary);
        await using NpgsqlCommand create = admin.CreateCommand($"CREATE DATABASE {name}");
        _ = await create.ExecuteNonQueryAsync(token);
        string connection = new NpgsqlConnectionStringBuilder(primary) { Database = name }.ConnectionString;
        return (connection, new PostgresAddress(new PostgresConnections(connection)) { Schema = schema });
    }

    public async Task<(string Direct, PostgresAddress Address)> ReplicatedAsync(CancellationToken token, Option<StoreSchema> schema = default) {
        (string direct, PostgresAddress address) = await DatabaseAsync(token, schema);
        await using NpgsqlDataSource primary = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand position = primary.CreateCommand("SELECT pg_current_wal_insert_lsn()");
        NpgsqlLogSequenceNumber created = Assert.IsType<NpgsqlLogSequenceNumber>(await position.ExecuteScalarAsync(token));
        await using NpgsqlDataSource replica = NpgsqlDataSource.Create(Standby);
        await using NpgsqlCommand catchUp = replica.CreateCommand($"WAIT FOR LSN '{created}' WITH (TIMEOUT '10s')");
        _ = await catchUp.ExecuteNonQueryAsync(token);
        return (direct, address with { Connections = Routes(direct) });
    }

    public PostgresConnections Routes(string direct) {
        NpgsqlConnectionStringBuilder pooled = new(direct) {
            Host = _pool.Hostname, Port = _pool.GetMappedPublicPort(PostgreSqlBuilder.PostgreSqlPort),
        };
        string read = new NpgsqlConnectionStringBuilder(Standby) {
            Database = pooled.Database,
        }.ConnectionString;
        return new PostgresConnections(direct, Some<PostgresSource>(pooled.ConnectionString), Some<PostgresSource>(read));
    }

    internal static async Task<T> WithPausedReplayAsync<T>(NpgsqlDataSource standby, Func<Task<T>> run, CancellationToken token) {
        await using NpgsqlCommand pause = standby.CreateCommand("SELECT pg_wal_replay_pause()");
        await using NpgsqlCommand resume = standby.CreateCommand("SELECT pg_wal_replay_resume()");
        try {
            _ = await pause.ExecuteNonQueryAsync(token);
            await WaitStrategy.WaitUntilAsync(async () => {
                await using NpgsqlCommand state = standby.CreateCommand("SELECT pg_get_wal_replay_pause_state() = 'paused'");
                return await state.ExecuteScalarAsync(token) is true;
            }, TimeSpan.FromMilliseconds(25), TimeSpan.FromSeconds(10), ct: token);
            return await run();
        } finally {
            _ = await resume.ExecuteNonQueryAsync(CancellationToken.None);
        }
    }

    public async ValueTask DisposeAsync() {
        await using INetwork network = _network;
        await Task.WhenAll(_pool.DisposeAsync().AsTask(), _standby.DisposeAsync().AsTask(), _primary.DisposeAsync().AsTask());
    }
}
