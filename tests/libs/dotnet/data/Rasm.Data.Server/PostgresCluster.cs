using System.IO.Compression;
using System.Runtime.InteropServices;
using DotNet.Testcontainers.Builders;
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
        string architecture = RuntimeInformation.OSArchitecture switch {
            Architecture.Arm64 => "arm64",
            Architecture.X64 => "amd64",
            var other => throw new PlatformNotSupportedException(other.ToString()),
        };
        using HttpClient http = new();
        const string Version = "v1.6.1";
        await using MemoryStream zip = new(await http.GetByteArrayAsync(
            new Uri($"https://github.com/timescale/pg_textsearch/releases/download/{Version}/pg-textsearch-{Version}-pg19-{architecture}.zip"), token));
        await using ZipArchive archive = await ZipArchive.CreateAsync(zip, ZipArchiveMode.Read, leaveOpen: false, entryNameEncoding: null, token);
        await using Stream package = await archive.Entries.Single().OpenAsync(token);
        await using MemoryStream deb = new();
        await package.CopyToAsync(deb, token);
        await _network.CreateAsync(token);
        PostgreSqlBuilder node = new PostgreSqlBuilder("pgvector/pgvector:1.0.0-pg19-trixie")
            .WithNetwork(_network)
            .WithResourceMapping(deb.ToArray(), FilePath.Of("/tmp/search.deb"))
            .WithCommand("-c", "fsync=on", "-c", "full_page_writes=on", "-c", "synchronous_commit=on",
                "-c", "wal_level=logical", "-c", "max_prepared_transactions=8", "-c", "max_parallel_maintenance_workers=0",
                "-c", "shared_preload_libraries=pg_textsearch");
        _nodes = [
            node.WithNetworkAliases("primary")
                .WithResourceMapping("echo 'host replication all all scram-sha-256' >> \"$PGDATA/pg_hba.conf\"\n"u8.ToArray(),
                    FilePath.Of("/docker-entrypoint-initdb.d/replication.sh"))
                .WithEntrypoint("bash", "-ec", """
                    dpkg-deb -x /tmp/search.deb /
                    exec docker-entrypoint.sh postgres "$@"
                    """, "--").Build(),
            node.WithEnvironment("PGPASSWORD", PostgreSqlBuilder.DefaultPassword)
                .WithEntrypoint("bash", "-ec", """
                    dpkg-deb -x /tmp/search.deb /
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
