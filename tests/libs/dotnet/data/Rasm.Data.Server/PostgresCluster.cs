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
    private readonly INetwork _network = new NetworkBuilder().Build();
    private readonly IContainer _pool;
    private ImmutableArray<PostgreSqlContainer> _nodes = [];

    public PostgresCluster()
        => _pool = new ContainerBuilder("edoburu/pgbouncer:v1.26.1-p1")
            .WithNetwork(_network)
            .WithPortBinding(PostgreSqlBuilder.PostgreSqlPort, assignRandomHostPort: true)
            .WithEnvironment("DB_HOST", "primary")
            .WithEnvironment("DB_USER", PostgreSqlBuilder.DefaultUsername)
            .WithEnvironment("DB_PASSWORD", PostgreSqlBuilder.DefaultPassword)
            .WithEnvironment("AUTH_TYPE", "scram-sha-256")
            .WithEnvironment("POOL_MODE", "transaction")
            .WithWaitStrategy(Wait.ForUnixContainer().UntilCommandIsCompleted("pg_isready", "-h", "localhost", "-U", PostgreSqlBuilder.DefaultUsername))
            .Build();

    public static IO<Instant> Now { get; } = IO.lift(TimeProvider.System.GetCurrentInstant);

    public string Standby => _nodes[1].GetConnectionString();

    public async ValueTask InitializeAsync() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await _network.CreateAsync(token);
        PostgreSqlBuilder node = new PostgreSqlBuilder("ghcr.io/bsamiee/zirbana-postgres:19@sha256:ef92f6a2cb50e2e064a2485846db9f3fbb5a73161fe86a287f1841d8aaf94d45")
            .WithNetwork(_network)
            .WithCommand(new OverwriteEnumerable<string>([
                "-c", "wal_level=logical", "-c", "max_prepared_transactions=8", "-c", "max_parallel_maintenance_workers=0",
                "-c", "shared_preload_libraries=pg_textsearch",
            ]));
        _nodes = [
            node.WithNetworkAliases("primary")
                .WithResourceMapping("echo 'host replication all all scram-sha-256' >> \"$PGDATA/pg_hba.conf\"\n"u8.ToArray(),
                    FilePath.Of("/docker-entrypoint-initdb.d/replication.sh"))
                .Build(),
            node.WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
                .WithEntrypoint("bash", "-ec", """
                    install -d -m 0700 -o postgres -g postgres "$PGDATA"
                    gosu postgres pg_basebackup -h primary -U "$POSTGRES_USER" -D "$PGDATA" -R -X stream -c fast
                    exec docker-entrypoint.sh postgres -c hot_standby_feedback=on "$@"
                    """, "--").Build(),
        ];
        await _nodes[0].StartAsync(token);
        await Task.WhenAll(_nodes[1].StartAsync(token), _pool.StartAsync(token));
    }

    public async Task<(string Direct, PostgresAddress Address)> DatabaseAsync(CancellationToken token, Option<StoreSchema> schema = default) {
        string name = $"test_{Guid.NewGuid():N}";
        await using NpgsqlDataSource admin = NpgsqlDataSource.Create(_nodes[0].GetConnectionString());
        await using NpgsqlCommand create = admin.CreateCommand($"CREATE DATABASE {name}");
        _ = await create.ExecuteNonQueryAsync(token);
        string connection = new NpgsqlConnectionStringBuilder(_nodes[0].GetConnectionString()) { Database = name }.ConnectionString;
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
        string pooled = new NpgsqlConnectionStringBuilder(direct) {
            Host = _pool.Hostname, Port = _pool.GetMappedPublicPort(PostgreSqlBuilder.PostgreSqlPort),
        }.ConnectionString;
        string read = new NpgsqlConnectionStringBuilder(_nodes[1].GetConnectionString()) {
            Database = new NpgsqlConnectionStringBuilder(direct).Database,
        }.ConnectionString;
        return new PostgresConnections(direct, Some((PostgresSource)pooled), Some((PostgresSource)read));
    }

    public async ValueTask DisposeAsync() {
        await _pool.DisposeAsync();
        await Task.WhenAll(_nodes.Select(static node => node.DisposeAsync().AsTask()));
        await _network.DisposeAsync();
    }
}
