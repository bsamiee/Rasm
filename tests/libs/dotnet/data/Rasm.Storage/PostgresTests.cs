using NodaTime;
using Rasm.Databases.Postgres;
using Rasm.Storage.Records;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.Storage.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class PostgresFixture : ICollectionFixture<InMemoryPostgres>;

file static class Databases {
    extension(InMemoryPostgres server) {
        internal async ValueTask<StoreAddress> ReconciledAsync(Option<StoreSchema> schema = default, params Seq<Type> events) {
            CancellationToken token = TestContext.Current.CancellationToken;
            PostgresAddress address = new(new PostgresConnections(await server.CreateDatabaseAsync(token))) { Schema = schema, EventTypes = events, ServerClock = false };
            _ = await address.Use(IO.pure(Instant.FromUnixTimeSeconds(1)), static store => store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe))).RunAsync(token);
            return address;
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class PostgresDocumentTests(InMemoryPostgres server) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresValueTests(InMemoryPostgres server) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresQueueTests(InMemoryPostgres server) : LocalQueueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync();
}

[Collection<PostgresFixture>]
public sealed class PostgresRecordTests(InMemoryPostgres server) : RecordTests {
    protected override ValueTask<StoreAddress> AddressAsync() => server.ReconciledAsync(Schema, typeof(Movement));
}

[Collection<PostgresFixture>]
public sealed class PostgresSearchTests(InMemoryPostgres server) : SearchTests("english", VectorIndexKind.Hnsw, VectorQuantization.Float32) {
    protected override ValueTask<StoreAddress> AddressAsync(StoreSchema schema) => server.ReconciledAsync(schema);
}
