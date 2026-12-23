using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Remote;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SqliteDocumentTests(Fixtures fixtures) : DocumentTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new SqliteAddress(FilePath.From(await fixtures.PathAsync("drafts.db")).ThrowIfFail());
}

public sealed class SqliteValueTests : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(new SqliteAddress());
}

public sealed class RemoteDocumentTests(Fixtures fixtures) : DocumentTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await Wire.ServeAsync(fixtures, new SqliteAddress(), Now, RemoteCatalog.Empty);
}

public sealed class RemoteValueTests(Fixtures fixtures) : ValueTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await Wire.ServeAsync(fixtures, new SqliteAddress(), Now, RemoteCatalog.Empty);
}

public sealed class SqliteRecordTests(Fixtures fixtures) : RecordTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new SqliteAddress(FilePath.From(await fixtures.PathAsync("ledger.db")).ThrowIfFail(), Schema, NodaTime.Duration.FromSeconds(5));
}

public sealed class RemoteRecordTests(Fixtures fixtures) : RecordTests {
    protected override async ValueTask<StoreAddress> AddressAsync() {
        RemoteCatalog catalog = RemoteCatalog.Empty.WithType(new StoreCodec<Position>.MsgPack()).WithType(new StoreCodec<Movement>.MsgPack());
        return await Wire.ServeAsync(fixtures, new SqliteAddress(Schema: Schema), Now, catalog);
    }

    [Fact]
    public async Task TypedOperationsRequireRegistrationAtBothEndsOfTheWire() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RemoteAddress endpoint = Assert.IsType<RemoteAddress>(await AddressAsync());
        RemoteCatalog clientOnly = RemoteCatalog.Empty.WithType(new StoreCodec<Movement>.MsgPack()).WithType(new StoreCodec<string>.MsgPack());
        RemoteAddress client = endpoint with { Catalog = clientOnly };
        await using Store remote = await client.Open(Now).RunAsync(token);
        _ = Expect.FailedReason(remote.Check(Tables.Select<Position>()), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Select<string>()), StorageReason.Unsupported);
    }

    [Fact]
    public async Task ARemoteStoreCannotAdvertiseInteractiveTransactionsOrClientSideQueries() {
        StoreAddress endpoint = await AddressAsync();
        await using Store remote = await endpoint.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(remote.Check(Operation.Transaction(static tx => tx.Run(KeyValue.Scan("keys")))), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Query(static _ => System.Array.Empty<int>().AsQueryable())), StorageReason.Unsupported);
    }
}
