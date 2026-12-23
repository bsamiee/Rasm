using Rasm.Storage.Records;
using Rasm.Databases.Postgres;
using Rasm.Databases.Tests.Postgres;
using Rasm.Storage.Tests.Contracts;
using Xunit;

namespace Rasm.Storage.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class PostgresFixture : ICollectionFixture<PostgresServer>;

file static class Databases {
    extension(PostgresServer server) {
        internal async ValueTask<StoreAddress> ReconciledAsync(Option<StoreSchema> schema = default) {
            CancellationToken token = TestContext.Current.CancellationToken;
            PostgresAddress database = (await server.DatabaseAsync(token, schema)).Address;
            PostgresAddress address = database with { EventTypes = [typeof(Movement)] };
            _ = await address.Use(PostgresServer.Now, static store => store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe))).RunAsync(token);
            return address;
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class PostgresDocumentTests(PostgresServer server) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresValueTests(PostgresServer server) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresQueueTests(PostgresServer server) : LocalQueueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresRecordTests(PostgresServer server) : RecordTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync(Schema);
}

[Collection<PostgresFixture>]
public sealed class PostgresSearchTests(PostgresServer server) : SearchTests("english", VectorIndexKind.Hnsw, VectorQuantization.Float32) {
    protected override ValueTask<StoreAddress> AddressAsync(StoreSchema schema) => server.ReconciledAsync(schema);
}
