using System.Text.Json.Nodes;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FolderQueueTests(Fixtures fixtures) : QueueTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new FolderAddress(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());

    [Fact]
    public async Task WorkWrittenByALaterVersionStaysClaimableAndADamagedFileHoldsBackNothingElse() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        WorkId damaged = (await store.Run(Work.Enqueue("jobs", "one", 1, Number, 1, priority: 1)).RunAsync(token)).Value;
        WorkId later = (await store.Run(Work.Enqueue("jobs", "one", 2, Number, 1)).RunAsync(token)).Value;
        string Row(WorkId id) => Path.Join(address.Root.To(), "jobs", $"{id.To():N}.work");
        await File.WriteAllTextAsync(Row(damaged), "{", token);
        JsonObject row = Assert.IsType<JsonObject>(JsonNode.Parse(await File.ReadAllTextAsync(Row(later), token)));
        row["Added"] = "by a later version";
        await File.WriteAllTextAsync(Row(later), row.ToJsonString(), token);

        Assert.Equal((later, 2), Assert.Single((await store.Run(Work.Lease("jobs", Worker, Minute, Number, Number, 2)).RunAsync(token)).Map(static lease => (lease.Id, lease.Data))));
        MaintenanceStep.Finding found = Assert.IsType<MaintenanceStep.Finding>(Assert.Single(
            await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention(FinishedWork: NodaTime.Duration.Zero))).RunAsync(token)));
        Assert.Equal(Row(damaged), found.Subject);
        Assert.True(File.Exists(Row(damaged)));
    }
}
