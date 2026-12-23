using System.Data.Common;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Configurations;
using DotNet.Testcontainers.Containers;
using Testcontainers.Xunit;
using Xunit.Sdk;

namespace Rasm.Testing.Containers;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class DatabaseServer<TBuilder, TContainer>(IMessageSink sink) : DbContainerFixture<TBuilder, TContainer>(sink)
    where TBuilder : IContainerBuilder<TBuilder, TContainer, IContainerConfiguration>, new()
    where TContainer : IContainer, IDatabaseContainer {
    public async Task<string> CreateDatabaseAsync(CancellationToken token) {
        string name = $"test_{Guid.NewGuid():N}";
        await using DbCommand create = CreateCommand($"CREATE DATABASE {name}");
        _ = await create.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        return new DbConnectionStringBuilder { ConnectionString = ConnectionString, ["Database"] = name }.ConnectionString;
    }
}
