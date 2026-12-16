using NodaTime;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

public abstract class StageTests {
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));
    protected abstract ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync();

    [Fact]
    public async Task AConflictOnTheLastDestinationLeavesTheEntireSealedSetDiscardable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StageManifest stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first"), ("b", "last")])).RunAsync(token);
        await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
        await write(stage.Entries[1].StagedKey, "two"u8.ToArray());
        _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("last"), new BlobSource.Bytes("occupied"u8.ToArray()))).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(stage.Commit(new Precondition.Absent())), DataReason.Taken);
        _ = await store.Run(stage.Discard()).RunAsync(token);
        _ = await store.Run(stage.Discard()).RunAsync(token);
        Assert.Equal(None, await store.Run(Blob.Head("first")).RunAsync(token));
        Assert.Equal(8L, Assert.Single((await store.Run(Blob.Head("last")).RunAsync(token)).ToSeq()).ByteCount);
        Assert.Empty(await store.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
    }

    [Fact]
    public async Task RecoverySkipsAnUnsealedSetButFinishesOtherSetsEvenWhenOneSealWasCorrupted() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            StageManifest pending = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "partial")])).RunAsync(token);
            StageManifest bad = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("b", "broken")])).RunAsync(token);
            StageManifest good = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("c", "ready")])).RunAsync(token);
            await write(pending.Entries[0].StagedKey, "work"u8.ToArray());
            await write(bad.Entries[0].StagedKey, "orig"u8.ToArray());
            await write(good.Entries[0].StagedKey, "finished"u8.ToArray());
            _ = await store.Run(bad.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await store.Run(good.Seal(DigestKind.Sha256)).RunAsync(token);
            await write(bad.Entries[0].StagedKey, "edit"u8.ToArray());
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)), DataReason.Corrupt);
        Assert.Equal(None, await reopened.Run(Blob.Head("partial")).RunAsync(token));
        Assert.Equal(None, await reopened.Run(Blob.Head("broken")).RunAsync(token));
        Assert.Equal(8L, Assert.Single((await reopened.Run(Blob.Head("ready")).RunAsync(token)).ToSeq()).ByteCount);
    }

    [Fact]
    public async Task ReusingAStageIdCannotRedirectASealOrChangeItsDigestAlgorithm() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StageManifest stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first")])).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(stage.StageId, "jobs", [("a", "other")])), DataReason.PreconditionFailed);
        _ = await Expect.FailReasonAsync(store.Run(stage.Commit()), DataReason.PreconditionFailed);
        await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
        _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(stage.Seal(DigestKind.Xxh128)), DataReason.PreconditionFailed);
        StageManifest committed = await store.Run(stage.Commit()).RunAsync(token);
        FileReceipt receipt = Assert.Single(Assert.IsType<StageState.Committed>(committed.State).Receipts);
        Assert.Equal("first", receipt.Key);
        Assert.Equal(System.Security.Cryptography.SHA256.HashData("one"u8), receipt.Digest.Bytes.ToArray());
    }
}

public sealed class FolderStageTests(Fixtures fixtures) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        return (new FolderAddress(FolderPath.From(root.FullName).ThrowIfFail()),
            (key, bytes) => File.WriteAllBytesAsync(Path.Join(root.FullName, key), bytes, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task AfterAPublishFailureTheDecisionIsIrreversibleAndRecoveryFinishesOnlyTheMissingFiles() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        string root = Assert.IsType<FolderAddress>(address).Root.To();
        string first = Path.Join(root, "first");
        string last = Path.Join(root, "last");
        _ = Directory.CreateDirectory(last);
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            StageManifest stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first"), ("b", "last")])).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
            await write(stage.Entries[1].StagedKey, "two"u8.ToArray());
            _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await store.Run(stage.Commit()).RequireFailureAsync();
            Assert.Equal("one", await File.ReadAllTextAsync(first, token));
            _ = await Expect.FailReasonAsync(store.Run(stage.Discard()), DataReason.PreconditionFailed);
        }

        Directory.Delete(last);
        await using Store reopened = await address.Open(Now).RunAsync(token);
        StageManifest recovered = Assert.Single(await reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero, new Precondition.Absent())).RunAsync(token));
        Seq<FileReceipt> receipts = Assert.IsType<StageState.Committed>(recovered.State).Receipts;
        Assert.Equal(Seq("first", "last"), receipts.Map(static receipt => receipt.Key));
        Assert.Equal("one", await File.ReadAllTextAsync(first, token));
        Assert.Equal("two", await File.ReadAllTextAsync(last, token));
        Assert.Empty(await reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
    }

    [Fact]
    public async Task RecoveryHonorsTheLiveWriterEvenAtZeroAgeAndIncludesTheExactStalenessBoundary() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        string root = Assert.IsType<FolderAddress>(address).Root.To();
        NodaTime.Duration age = NodaTime.Duration.FromMinutes(5);
        Instant cutoff = Instant.FromUtc(2025, 1, 1, 0, 0);
        await using Store recovery = await address.Open(IO.pure(cutoff + age)).RunAsync(token);
        string staged;
        await using (Store owner = await address.Open(Now).RunAsync(token)) {
            StageManifest stage = await owner.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "frame")])).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "image"u8.ToArray());
            _ = await owner.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
            staged = new FileInfo(Path.Join(root, stage.Entries[0].StagedKey)).DirectoryName ?? throw new DirectoryNotFoundException();
            Assert.Empty(await recovery.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
        }

        Directory.SetLastWriteTimeUtc(staged, (cutoff + NodaTime.Duration.FromSeconds(1)).ToDateTimeUtc());
        Assert.Empty(await recovery.Run(StagedSet.Recover("jobs", age)).RunAsync(token));
        Directory.SetLastWriteTimeUtc(staged, cutoff.ToDateTimeUtc());
        _ = Assert.Single(await recovery.Run(StagedSet.Recover("jobs", age)).RunAsync(token));
        Assert.Equal("image", await File.ReadAllTextAsync(Path.Join(root, "frame"), token));
    }

    [Fact]
    public async Task ACaseOnlyCollisionCannotMakeTwoEntriesPublishToOneFile() {
        (StoreAddress address, _) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "Image"), ("b", "image")])), DataReason.Invalid);
        _ = Expect.FailedReason(store.Check(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first"), ("A", "second")])), DataReason.Invalid);
    }
}
