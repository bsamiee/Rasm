using System.Security.Cryptography;
using System.Text.RegularExpressions;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class StageTests {
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));

    protected abstract ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync();

    [Fact]
    public async Task ANegativeRecoveryAgeCannotTurnIntoAnUnboundedSweep() {
        (StoreAddress address, _) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Recover("jobs", NodaTime.Duration.FromTicks(-1))), StorageReason.Invalid);
    }

    public static TheoryData<Seq<(string RelativeName, string DestinationKey)>> AmbiguousSets
        => [
            Seq<(string, string)>(),
            Seq(("a", "first"), ("a", "last")),
            Seq(("a", "first"), ("b", "first")),
        ];

    [Theory]
    [MemberData(nameof(AmbiguousSets), DisableDiscoveryEnumeration = true)]
    public async Task AnInvalidSetCannotReserveItsId(Seq<(string RelativeName, string DestinationKey)> entries) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, _) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Guid id = Guid.NewGuid();
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(id, "jobs", entries)), StorageReason.Invalid);
        StagedSet prepared = await store.Run(StagedSet.Prepare(id, "jobs", [("fixed", "repaired")])).RunAsync(token);
        _ = await store.Run(prepared.Discard()).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(prepared.Seal(DigestKind.Sha256)), StorageReason.NotFound);
    }

    [Fact]
    public async Task ARepeatedSealCannotBlessBytesChangedAfterTheOriginalSeal() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        Operation<StagedSet> prepare = StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "cover"), ("b", "back")]);
        StagedSet stage;
        await using (Store writer = await address.Open(Now).RunAsync(token)) {
            stage = await writer.Run(prepare).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "left"u8.ToArray());
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        StagedSet resumed = await reopened.Run(prepare).RunAsync(token);
        await write(resumed.Entries[1].StagedKey, "right"u8.ToArray());
        _ = await reopened.Run(resumed.Seal(DigestKind.Sha256)).RunAsync(token);
        await write(resumed.Entries[1].StagedKey, "wrong"u8.ToArray());
        StagedSet replayed = await reopened.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        Assert.Equal(StagePhase.Sealed, replayed.State.Phase);
        Seq<FileReceipt> receipts = replayed.Receipts;
        Assert.Equal(SHA256.HashData("right"u8), receipts[1].Digest.Bytes.ToArray());
        _ = await Expect.FailReasonAsync(reopened.Run(stage.Commit()), StorageReason.Corrupt);
        Assert.Equal(None, await reopened.Run(Blob.Head("cover")).RunAsync(token));
        Assert.Equal(None, await reopened.Run(Blob.Head("back")).RunAsync(token));
        _ = await reopened.Run(stage.Discard()).RunAsync(token);
    }

    [Fact]
    public async Task AConflictOnTheLastDestinationLeavesTheEntireSealedSetDiscardable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StagedSet stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first"), ("b", "last")])).RunAsync(token);
        await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
        await write(stage.Entries[1].StagedKey, "two"u8.ToArray());
        _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("last"), new BlobSource.Bytes("occupied"u8.ToArray()))).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(stage.Commit(new Precondition.Absent())), StorageReason.Taken);
        _ = await store.Run(stage.Discard()).RunAsync(token);
        _ = await store.Run(stage.Discard()).RunAsync(token);
        Assert.Equal(None, await store.Run(Blob.Head("first")).RunAsync(token));
        Option<byte[]> survivor = await store.Run(Blob.Read("last", static (_, content) => IO.liftVAsync(env => SHA256.HashDataAsync(content, env.Token)))).RunAsync(token);
        Assert.Equal(SHA256.HashData("occupied"u8), Assert.Single(survivor.ToSeq()));
        Assert.Empty(await store.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
    }

    [Fact]
    public async Task RecoveryDiscardsUnsealedWorkAndFinishesGoodSetsWhileReportingEveryCorruptSeal() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        StagedSet pending;
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            pending = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "partial")])).RunAsync(token);
            StagedSet bad = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("b", "broken")])).RunAsync(token);
            StagedSet good = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("c", "ready")])).RunAsync(token);
            StagedSet other = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("d", "damaged")])).RunAsync(token);
            await write(other.Entries[0].StagedKey, "once"u8.ToArray());
            _ = await store.Run(other.Seal(DigestKind.Sha256)).RunAsync(token);
            await write(other.Entries[0].StagedKey, "lost"u8.ToArray());
            await write(pending.Entries[0].StagedKey, "work"u8.ToArray());
            await write(bad.Entries[0].StagedKey, "orig"u8.ToArray());
            await write(good.Entries[0].StagedKey, "finished"u8.ToArray());
            _ = await store.Run(bad.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await store.Run(good.Seal(DigestKind.Sha256)).RunAsync(token);
            await write(bad.Entries[0].StagedKey, "edit"u8.ToArray());
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        Error failed = await reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RequireFailureAsync();
        Assert.Equal(Seq(Some(StorageReason.Corrupt), Some(StorageReason.Corrupt)), failed.Faults<StorageReason>().Map(static fault => fault.Reason));
        _ = await Expect.FailReasonAsync(reopened.Run(pending.Seal(DigestKind.Sha256)), StorageReason.NotFound);
        Assert.Equal(None, await reopened.Run(Blob.Head("damaged")).RunAsync(token));
        Assert.Equal(None, await reopened.Run(Blob.Head("partial")).RunAsync(token));
        Assert.Equal(None, await reopened.Run(Blob.Head("broken")).RunAsync(token));
        Option<byte[]> published = await reopened.Run(Blob.Read("ready", static (_, content) => IO.liftVAsync(env => SHA256.HashDataAsync(content, env.Token)))).RunAsync(token);
        Assert.Equal(SHA256.HashData("finished"u8), Assert.Single(published.ToSeq()));
    }

    [Fact]
    public async Task ReusingAStageIdCannotRedirectASealOrChangeItsDigestAlgorithm() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StagedSet stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first")])).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(stage.StageId, "jobs", [("a", "other")])), StorageReason.PreconditionFailed);
        _ = await Expect.FailReasonAsync(store.Run(stage.Commit()), StorageReason.PreconditionFailed);
        await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
        _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(stage.Seal(DigestKind.Xxh128)), StorageReason.PreconditionFailed);
        StagedSet committed = await store.Run(stage.Commit()).RunAsync(token);
        Assert.Equal(StagePhase.Published, committed.State.Phase);
        FileReceipt receipt = Assert.Single(committed.Receipts);
        BlobMeta published = Assert.Single((await store.Run(Blob.Head("first")).RunAsync(token)).ToSeq());
        Assert.Equal(("first", Some(published.Revision)), (receipt.Key, receipt.Revision));
        Assert.Equal(SHA256.HashData("one"u8), receipt.Digest.Bytes.ToArray());
        Assert.Equal(None, await store.Run(Blob.Head("other")).RunAsync(token));
    }
}

public sealed class FolderStageTests(Fixtures fixtures) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        return (new FolderAddress(FolderPath.From(root.FullName).ThrowIfFail()),
            (key, bytes) => File.WriteAllBytesAsync(Path.Join(root.FullName, key), bytes, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task AnIdenticalReplacementFileDoesNotInheritTheOriginalFilesSeal() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        string root = Assert.IsType<FolderAddress>(address).Root.To();
        await using Store store = await address.Open(Now).RunAsync(token);
        StagedSet stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "destination")])).RunAsync(token);
        string key = Assert.Single(stage.Entries).StagedKey;
        await write(key, "original"u8.ToArray());
        _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        string staged = Path.Join(root, key);
        string copy = Path.Join(root, "copy");
        File.Copy(staged, copy);
        File.Move(copy, staged, overwrite: true);

        _ = await Expect.FailReasonAsync(store.Run(stage.Commit()), StorageReason.Corrupt);
        _ = await store.Run(stage.Discard()).RunAsync(token);
        Assert.False(File.Exists(Path.Join(root, "destination")));
        Assert.False(File.Exists(staged));
    }

    [Fact]
    public async Task ASealedSetIsFinishedAfterARestartNumbersItsVolumeAnew() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, Func<string, byte[], Task> write) = await WorkspaceAsync();
        string root = Assert.IsType<FolderAddress>(address).Root.To();
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            StagedSet stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "sheet")])).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "plan"u8.ToArray());
            _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
        }

        string manifest = Assert.Single(Directory.EnumerateFiles(root, "*.manifest", SearchOption.AllDirectories));
        string noted = await File.ReadAllTextAsync(manifest, token);
        string mounted = Regex.Replace(noted, """(?<="Item1":\s*)\d+""", "7", RegexOptions.None, TimeSpan.FromSeconds(1));
        Assert.NotEqual(noted, mounted, StringComparer.Ordinal);
        await File.WriteAllTextAsync(manifest, mounted, token);

        await using Store reopened = await address.Open(Now).RunAsync(token);
        _ = Assert.Single(await reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
        Assert.Equal("plan", await File.ReadAllTextAsync(Path.Join(root, "sheet"), token));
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
            StagedSet stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first"), ("b", "last")])).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "one"u8.ToArray());
            await write(stage.Entries[1].StagedKey, "two"u8.ToArray());
            _ = await store.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
            Error blocked = await store.Run(stage.Commit()).RequireFailureAsync();
            Assert.True(StorageReason.AccessDenied.IsCauseOf(blocked) || StorageReason.Unavailable.IsCauseOf(blocked), blocked.ToString());
            Assert.Equal("one", await File.ReadAllTextAsync(first, token));
            _ = await Expect.FailReasonAsync(store.Run(stage.Discard()), StorageReason.PreconditionFailed);
        }

        DateTime sentinel = DateTime.UnixEpoch.AddDays(1);
        File.SetLastWriteTimeUtc(first, sentinel);
        Directory.Delete(last);
        await using Store reopened = await address.Open(Now).RunAsync(token);
        StagedSet recovered = Assert.Single(await reopened.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero, new Precondition.Absent())).RunAsync(token));
        Assert.Equal(StagePhase.Published, recovered.State.Phase);
        Seq<FileReceipt> receipts = recovered.Receipts;
        Assert.Equal(Seq("first", "last"), receipts.Map(static receipt => receipt.Key));
        Assert.Equal("one", await File.ReadAllTextAsync(first, token));
        Assert.Equal(sentinel, File.GetLastWriteTimeUtc(first));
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
            StagedSet stage = await owner.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "frame")])).RunAsync(token);
            await write(stage.Entries[0].StagedKey, "image"u8.ToArray());
            _ = await owner.Run(stage.Seal(DigestKind.Sha256)).RunAsync(token);
            staged = new FileInfo(Path.Join(root, stage.Entries[0].StagedKey)).DirectoryName ?? throw new DirectoryNotFoundException();
            await using Store probe = await address.Open(IO.fail<Instant>(Error.New("No clock for unconditional recovery"))).RunAsync(token);
            Assert.Empty(await probe.Run(StagedSet.Recover("jobs", NodaTime.Duration.Zero)).RunAsync(token));
        }

        Assert.False(File.Exists(Path.ChangeExtension(staged, ".lock")));
        Directory.SetLastWriteTimeUtc(staged, (cutoff + NodaTime.Duration.FromSeconds(1)).ToDateTimeUtc());
        Assert.Empty(await recovery.Run(StagedSet.Recover("jobs", age)).RunAsync(token));
        Directory.SetLastWriteTimeUtc(staged, cutoff.ToDateTimeUtc());
        _ = Assert.Single(await recovery.Run(StagedSet.Recover("jobs", age)).RunAsync(token));
        Assert.Equal("image", await File.ReadAllTextAsync(Path.Join(root, "frame"), token));
    }

    [Theory]
    [InlineData("a", "Image", "b", "image")]
    [InlineData("a", "first", "A", "second")]
    public async Task ACaseOnlyCollisionCannotMakeTwoEntriesPublishToOneFile(string first, string target, string second, string other) {
        (StoreAddress address, _) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(StagedSet.Prepare(Guid.NewGuid(), "jobs", [(first, target), (second, other)])), StorageReason.Invalid);
    }
}
