#if NET11_0_OR_GREATER
using System.Data.Common;
using Npgsql;
using Testcontainers.PostgreSql;
using Xunit.Sdk;

namespace Rasm.Testing.Containers;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class PostgresServer(IMessageSink sink) : DatabaseServer<PostgreSqlBuilder, PostgreSqlContainer>(sink) {
    protected static ImmutableArray<string> Settings { get; } = ["-c", "listen_addresses=*", "-c", "max_parallel_maintenance_workers=0", "-c", "shared_preload_libraries=pg_textsearch"];

    protected static PostgreSqlBuilder Pinned => new(ContainerImages.Pinned("postgres-text-search"));

    public override DbProviderFactory DbProviderFactory => NpgsqlFactory.Instance;
}

public sealed class InMemoryPostgres(IMessageSink sink) : PostgresServer(sink) {
    protected override PostgreSqlBuilder Configure() => Pinned.WithCommand([.. Settings]).WithTmpfsMount("/var/lib/postgresql");
}
#endif
