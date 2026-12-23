using Rasm.Storage.Records;
using Rasm.Databases.Postgres;
using Rasm.Databases.Tests.Postgres;
using Rasm.Storage.Tests.Contracts;
using Xunit;

namespace Rasm.Storage.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

file static class Databases {
    extension(PostgresCluster cluster) {
        internal async ValueTask<StoreAddress> ReconciledAsync(Option<StoreSchema> schema = default) {
            CancellationToken token = TestContext.Current.CancellationToken;
            PostgresAddress database = (await cluster.DatabaseAsync(token, schema)).Address;
            PostgresAddress address = database with { EventTypes = [typeof(Movement)] };
            _ = await address.Use(PostgresCluster.Now, static store => store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe))).RunAsync(token);
            return address;
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class PostgresDocumentTests(PostgresCluster cluster) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresValueTests(PostgresCluster cluster) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresQueueTests(PostgresCluster cluster) : LocalQueueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresRecordTests(PostgresCluster cluster) : RecordTests {
    protected override ValueTask<StoreAddress> AddressAsync() => cluster.ReconciledAsync(Schema);
}

[Collection<PostgresFixture>]
public sealed class PostgresSearchTests(PostgresCluster cluster) : SearchTests("english", VectorIndexKind.Hnsw, VectorQuantization.Float32) {
    protected override ValueTask<StoreAddress> AddressAsync(StoreSchema schema) => cluster.ReconciledAsync(schema);
}
