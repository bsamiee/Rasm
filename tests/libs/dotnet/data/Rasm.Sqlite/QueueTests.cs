using Rasm.Storage.Records;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteQueueTests(Fixtures fixtures) : QueueTests(fixtures.RemoteAsync);

public sealed class SqliteQueueTests(Fixtures fixtures) : LocalQueueTests(async _ =>
    new SqliteAddress(await fixtures.DatabaseAsync("jobs.db"), BusyTimeout: Minute)) {
    [Fact]
    public async Task RetentionCannotReleaseADeduplicationKeyOneNanosecondBeforeItsWindowCloses() {
        await using Store store = await OpenAsync();
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("pay", "one", 1, Number, 1, dedupe: new Dedupe("invoice", NodaTime.Duration.FromNanoseconds(101)));
        WriteOutcome<Guid> first = await store.Run(enqueue).RunTestAsync();
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", Worker, Minute, Number, Number)).RunTestAsync());
        _ = await store.Run(lease.Finish(WorkOutcome.Complete)).RunTestAsync();
        Maintenance maintenance = new(FinishedWork: NodaTime.Duration.Zero);
        Clock.Advance(TimeSpan.FromTicks(1));
        _ = await store.Run(maintenance.Run()).RunTestAsync();
        Assert.Equal(new WriteOutcome<Guid>(first.Value, Deduplicated: true), await store.Run(enqueue).RunTestAsync());
        Clock.Advance(TimeSpan.FromTicks(1));
        _ = await store.Run(maintenance.Run()).RunTestAsync();
        Assert.Empty(await store.Run(Work.Inspect("pay", Number, Number)).RunTestAsync());
    }
}
