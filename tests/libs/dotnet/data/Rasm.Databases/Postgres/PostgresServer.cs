using DotNet.Testcontainers.Configurations;
using NodaTime;
using Npgsql;
using Rasm.Databases.Postgres;
using Rasm.Storage.Records;
using Rasm.Testing;
using Testcontainers.PostgreSql;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class PostgresServer : IAsyncLifetime {
    private readonly PostgreSqlContainer _container;

    public PostgresServer() : this(Node.WithTmpfsMount("/var/lib/postgresql")) { }

    internal PostgresServer(PostgreSqlBuilder node) => _container = node.Build();

    internal static PostgreSqlBuilder Node => new PostgreSqlBuilder(ContainerImages.Pinned("postgres-text-search"))
        .WithCommand(new OverwriteEnumerable<string>([
            "-c", "listen_addresses=*", "-c", "wal_level=logical",
            "-c", "max_prepared_transactions=8", "-c", "max_parallel_maintenance_workers=0",
            "-c", "shared_preload_libraries=pg_textsearch",
        ]));

    public static IO<Instant> Now { get; } = IO.lift(TimeProvider.System.GetCurrentInstant);

    public async ValueTask InitializeAsync() => await _container.StartAsync(TestContext.Current.CancellationToken);

    public async Task<(string Direct, PostgresAddress Address)> DatabaseAsync(CancellationToken token, Option<StoreSchema> schema = default) {
        string name = $"test_{Guid.NewGuid():N}";
        string server = _container.GetConnectionString();
        await using NpgsqlDataSource admin = NpgsqlDataSource.Create(server);
        await using NpgsqlCommand create = admin.CreateCommand($"CREATE DATABASE {name}");
        _ = await create.ExecuteNonQueryAsync(token);
        string connection = new NpgsqlConnectionStringBuilder(server) { Database = name }.ConnectionString;
        return (connection, new PostgresAddress(new PostgresConnections(connection)) { Schema = schema });
    }

    public ValueTask DisposeAsync() => _container.DisposeAsync();
}
