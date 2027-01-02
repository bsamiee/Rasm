using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Remote;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteDocumentTests(Fixtures fixtures) : DocumentTests(fixtures.RemoteAsync);

public sealed class RemoteRecordTests(Fixtures fixtures) : RecordTests(async now => await Wire.ServeAsync(fixtures, new SqliteAddress(Schema: Schema).WithEvent<Movement>("movement"), now,
    RemoteCatalog.Empty.WithType("position", new StoreCodec<Position>.MsgPack()).Bind(static catalog => catalog.WithType("movement", new StoreCodec<Movement>.MsgPack())).ThrowIfFail())) {
    [Fact]
    public async Task TypedOperationsRequireRegistrationAtBothEndsOfTheWire() {
        RemoteAddress endpoint = Assert.IsType<RemoteAddress>(await AddressAsync());
        RemoteCatalog clientOnly = RemoteCatalog.Empty.WithType("movement", new StoreCodec<Movement>.MsgPack()).Bind(static catalog => catalog.WithType("string", new StoreCodec<string>.MsgPack())).ThrowIfFail();
        RemoteAddress client = endpoint with { Catalog = clientOnly };
        await using Store remote = await client.Open(Now).RunTestAsync();
        _ = Expect.FailedReason(remote.Check(Tables.Select<Position>()), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Select<string>()), StorageReason.Unsupported);
    }

    [Fact]
    public async Task ARemoteStoreCannotAdvertiseInteractiveTransactionsOrClientSideQueries() {
        await using Store remote = await OpenAsync();
        _ = Expect.FailedReason(remote.Check(Operation.Transaction(static tx => tx.Run(KeyValue.Scan("keys")))), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Query(static _ => System.Array.Empty<int>().AsQueryable())), StorageReason.Unsupported);
    }
}

public sealed class RemoteValueTests(Fixtures fixtures) : ValueTests(fixtures.RemoteAsync);

public sealed class SqliteDocumentTests(Fixtures fixtures) : DocumentTests(async _ => new SqliteAddress(await fixtures.DatabaseAsync("drafts.db")));

public sealed class SqliteRecordTests(Fixtures fixtures) : RecordTests(async _ =>
    new SqliteAddress(await fixtures.DatabaseAsync("ledger.db"), Schema, NodaTime.Duration.FromSeconds(5)).WithEvent<Movement>("movement"));

public sealed class SqliteValueTests() : ValueTests(static _ => ValueTask.FromResult<StoreAddress>(new SqliteAddress()));
