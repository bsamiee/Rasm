using Rasm.Data.Records;
using Rasm.Data.Server.Postgres;
using Rasm.Data.Server.Tests;
using Rasm.Data.Tests.Contracts;
using Xunit;

namespace Rasm.Data.Tests;

[Collection<PostgresCollection>]
public sealed class PostgresDocumentTests(PostgresCluster cluster) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresCollection>]
public sealed class PostgresValueTests(PostgresCluster cluster) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresCollection>]
public sealed class PostgresQueueTests(PostgresCluster cluster) : LocalQueueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresCollection>]
public sealed class PostgresRecordTests(PostgresCluster cluster) : RecordTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync(Schema);
}

[Collection<PostgresCollection>]
public sealed class PostgresSearchTests(PostgresCluster cluster) : SearchTests("english") {
    protected override ValueTask<StoreAddress> AddressAsync(StoreSchema schema) => cluster.ReconciledAsync(schema);
}

file static class Databases {
    extension(PostgresCluster cluster) {
        internal async ValueTask<StoreAddress> ReconciledAsync(Option<StoreSchema> schema = default) {
            CancellationToken token = TestContext.Current.CancellationToken;
            var (_, database) = await cluster.DatabaseAsync(token, schema);
            PostgresAddress address = database with { EventTypes = [typeof(Movement)] };
            _ = await address.Use(PostgresCluster.Now, static store => store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe))).RunAsync(token);
            return address;
        }
    }
}
