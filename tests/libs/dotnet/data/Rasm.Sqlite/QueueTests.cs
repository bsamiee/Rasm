using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Remote;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteQueueTests(Fixtures fixtures) : QueueTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await Wire.ServeAsync(fixtures, new SqliteAddress(), Now, RemoteCatalog.Empty);
}

public sealed class SqliteQueueTests(Fixtures fixtures) : LocalQueueTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new SqliteAddress(FilePath.From(await fixtures.PathAsync("jobs.db")).ThrowIfFail(), BusyTimeout: Minute);

    [Fact]
    public async Task RetentionCannotReleaseADeduplicationKeyOneNanosecondBeforeItsWindowCloses() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await (await AddressAsync()).Open(Now).RunAsync(token);
        Operation<WriteOutcome<WorkId>> enqueue = Work.Enqueue("pay", "one", 1, Number, 1, dedupe: new Dedupe("invoice", NodaTime.Duration.FromNanoseconds(101)));
        WriteOutcome<WorkId> first = await store.Run(enqueue).RunAsync(token);
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", Worker, Minute, Number, Number)).RunAsync(token));
        _ = await store.Run(lease.Finish(new WorkOutcome.Complete())).RunAsync(token);
        Retention retention = new(FinishedWork: NodaTime.Duration.Zero);
        Clock.Advance(TimeSpan.FromTicks(1));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Equal(new WriteOutcome<WorkId>.Deduplicated(first.Value), await store.Run(enqueue).RunAsync(token));
        Clock.Advance(TimeSpan.FromTicks(1));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Empty(await store.Run(Work.Inspect("pay", Number, Number)).RunAsync(token));
    }
}
