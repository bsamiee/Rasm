using System.Security.Cryptography;
using CsCheck;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FolderDocumentTests(Fixtures fixtures) : DocumentTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new FolderAddress(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());

    [Fact]
    public async Task ACrashBetweenMetadataAndContentPublicationKeepsThePreviousSchemaAndWriteRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        string root = address.Root.To();
        string page = Path.Join(root, "drafts", "page.json");
        string previous = Path.Join(root, "previous");
        Revision committed;
        Revision pending;
        await using (Store writer = await address.Open(Now).RunAsync(token)) {
            committed = await writer.Run(Document.Put("drafts", "page", new EncodedBytes(CodecKind.Json, "1"u8.ToArray()), schemaVersion: 1)).RunAsync(token);
            File.Copy(page, previous);
            File.SetLastWriteTimeUtc(previous, File.GetLastWriteTimeUtc(page));
            pending = await writer.Run(Document.Put("drafts", "page", new EncodedBytes(CodecKind.Json, "[2,3]"u8.ToArray()), schemaVersion: 2)).RunAsync(token);
        }

        File.Move(previous, page, overwrite: true);

        await using Store recovered = await address.Open(Now).RunAsync(token);
        Stored<Unit> entry = Assert.Single(await recovered.Run(Document.List("drafts")).RunAsync(token));
        Assert.Equal((committed, Some(1), new FileInfo(page).Length), (entry.Revision, entry.SchemaVersion, entry.ByteCount));
        _ = await Expect.FailReasonAsync(recovered.Run(Document.Delete("drafts", "page", new Precondition.Matching(pending))), StorageReason.Conflict);
        Assert.True(await recovered.Run(Document.Delete("drafts", "page", new Precondition.Matching(committed))).RunAsync(token));
        Assert.False(File.Exists(page));
    }

    [Fact]
    public async Task ReplacementBytesCannotInheritAnotherRevisionsSchemaEvenWithTheSameLengthAndTimestamp() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        DocumentSet<int> drafts = new("drafts", Number, WriteVersion: 1);
        Revision previous = await store.Run(drafts.Put("page", 1)).RunAsync(token);
        string page = Path.Join(address.Root.To(), "drafts", "page.msgpack");
        DateTime written = File.GetLastWriteTimeUtc(page);
        await File.WriteAllBytesAsync(page, [2], token);
        File.SetLastWriteTimeUtc(page, written);

        _ = await Expect.FailReasonAsync(store.Run((drafts with { Schema = new SchemaRange(Maximum: 1) }).Read("page")), StorageReason.Contended);

        string replacement = Path.Join(address.Root.To(), "replacement");
        await File.WriteAllBytesAsync(replacement, [3], token);
        File.SetLastWriteTimeUtc(replacement, written);
        File.Move(replacement, page, overwrite: true);

        Stored<int> current = Assert.Single((await store.Run(drafts.Read("page")).RunAsync(token)).Bind(static entry => entry.Present).ToSeq());
        Assert.Equal((3, Option<int>.None), (current.Value, current.SchemaVersion));
        Assert.NotEqual(previous, current.Revision);
    }

    [Theory(Timeout = 30000)]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AddingOrRemovingThePrefixDirectoryInvalidatesTheWatch(bool adding) {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        string parts = Path.Join(address.Root.To(), "drafts", "parts");
        string staged = Directory.CreateDirectory(adding ? Path.Join(address.Root.To(), "staged") : parts).FullName;
        await using Store store = await address.Open(Now).RunAsync(token);
        await using WatchSubscription subscription = await store.Run(ChangeNotice.Subscribe("drafts", "parts/")).RunAsync(token);
        ValueTask<Option<ChangeNotice>> first = subscription.Notices
            .ReduceIO(Option<ChangeNotice>.None, static (_, notice) => Reduced.DoneIO(Some(notice))).RunAsync(token);
        Action change = adding ? () => Directory.Move(staged, parts) : () => Directory.Delete(parts);
        change();

        Assert.Equal(ChangeKind.Invalidated, Assert.Single((await first).ToSeq()).Kind);
    }

    [Fact]
    public async Task ARejectedLastEditLeavesTheLiveViewAndEveryBackingFileUntouched() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        DirectoryInfo drafts = Directory.CreateDirectory(Path.Join(address.Root.To(), "drafts"));
        string first = Path.Join(drafts.FullName, "a.json");
        await File.WriteAllTextAsync(first, "1", token);
        await File.WriteAllTextAsync(Path.Join(drafts.FullName, "b.json"), "2", token);
        await using Store store = await address.Open(Now).RunAsync(token);
        await using LiveView<Seq<Stored<Unit>>> view = await ChangeNotice.Live(store, Document.List("drafts"), "drafts").RunAsync(token);

        _ = await Expect.FailReasonAsync(view.Apply(static rows => rows
            .Traverse(static Fin<Stored<Unit>> (row) => row.Key is "b" ? Fault.Of(StorageReason.Invalid, row.Key) : row with { SchemaVersion = 2 }).As()
            .Map(static edits => Operation.Traverse(edits, static row =>
                Document.Put("drafts", row.Key, new EncodedBytes(CodecKind.Json, "3"u8.ToArray()), schemaVersion: row.SchemaVersion)).Map(static _ => unit))), StorageReason.Invalid);
        Assert.Equal("1", await File.ReadAllTextAsync(first, token));
        Assert.Equal("2", await File.ReadAllTextAsync(Path.Join(drafts.FullName, "b.json"), token));
        Assert.Equal(Seq(("a", Option<int>.None), ("b", Option<int>.None)), (await view.Read.RunAsync(token)).Value.Map(static row => (row.Key, row.SchemaVersion)));
    }
}

public abstract class BlobTests() : ListingTests(
    static key => Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes("x"u8.ToArray())).Map(static _ => unit),
    static key => Blob.Delete(key),
    static page => Blob.List(page).Map(static rows => rows.Map(static row => row.Key))) {

    protected virtual Task<(StorageReason Replace, StorageReason Delete)> StaleConditionsAsync(StoreAddress address) => Task.FromResult((StorageReason.Conflict, StorageReason.Conflict));

    [Fact]
    public async Task AStoredCopyOverridesOnlyNamedHeadersRegardlessOfMetadataKeyCase() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        BlobHeaders original = new("text/plain", "identity", Map(("owner", "old"), ("license", "private")));
        BlobHeaders changed = new("text/csv", Metadata: Map(("OWNER", "new")));
        _ = await store.Run(Blob.Write(new BlobTarget.Named("source"), new BlobSource.Bytes("a,b"u8.ToArray()), original)).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("copy"), new BlobSource.Stored("source"), changed)).RunAsync(token);
        _ = await store.Run(Blob.Delete("source")).RunAsync(token);

        BlobHeaders headers = Assert.Single((await store.Run(Blob.Head("copy")).RunAsync(token)).ToSeq()).Headers;
        Assert.Equal(Some("text/csv"), headers.ContentType);
        Assert.Equal(Some("identity"), headers.ContentEncoding);
        Assert.Equal(2, headers.Metadata.Count);
        Assert.Equal(Some("new"), headers.Metadata.Find("owner") || headers.Metadata.Find("OWNER"));
        Assert.Equal(Some("private"), headers.Metadata.Find("license"));
    }

    [Fact]
    public async Task ConcurrentContentAddressedWritesPublishOneObjectAndBothIdentifyItsRevision() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store left = await address.Open(Now).RunAsync(token);
        await using Store right = await address.Open(Now).RunAsync(token);
        byte[] data = "shared"u8.ToArray();
        Operation<WriteOutcome<FileReceipt>> write = Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256), new BlobSource.Bytes(data));
        WriteOutcome<FileReceipt>[] results = await Fixtures.TogetherAsync(
            () => left.Run(write).RunAsync(token).AsTask(),
            () => right.Run(write).RunAsync(token).AsTask());
        BlobMeta only = Assert.Single(await right.Run(Blob.List(new Page(Prefix: "objects/"))).RunAsync(token));

        byte[] expected = SHA256.HashData(data);
        Assert.Equal($"objects/{Convert.ToHexStringLower(expected)}", only.Key);
        _ = Assert.Single(results, static outcome => outcome is WriteOutcome<FileReceipt>.Deduplicated);
        Assert.All(results, outcome => {
            Assert.Equal(only.Key, outcome.Value.Key);
            Assert.Equal(Some(only.Revision), outcome.Value.Revision);
            Assert.Equal(expected, outcome.Value.Digest.Bytes.ToArray());
            Assert.Equal(data.LongLength, outcome.Value.ByteCount);
        });
    }

    [Fact]
    public async Task AContentAddressCannotSilentlyIgnoreAWriteCondition() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes("work"u8.ToArray()), when: new Precondition.Exists())), StorageReason.Invalid);
    }

    [Fact]
    public async Task RangesStopAtTheRequestedBoundaryOrEofAndRefuseAnOffsetAtEof() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        byte[] data = new byte[4097];
        new Random(31).NextBytes(data);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes(data))).RunAsync(token);
        Operation<Option<byte[]>> Slice(long offset, long length)
            => Blob.Read("file", static (_, stream) => IO.liftAsync(async env => {
                await using MemoryStream copy = new();
                await stream.CopyToAsync(copy, env.Token).ConfigureAwait(false);
                return copy.ToArray();
            }), new BlobRead.Range(offset, length));

        await Gen.Int[0, data.Length - 1].Select(Gen.Int[1, data.Length * 2]).SampleAsync(async (offset, length) => {
            byte[] actual = Assert.Single((await store.Run(Slice(offset, length)).RunAsync(token)).ToSeq());
            Assert.Equal(data.Skip(offset).Take(length), actual);
        }, iter: 20, threads: 1);
        Assert.Equal(new[] { data[^1] }, Assert.Single((await store.Run(Slice(data.Length - 1, 2)).RunAsync(token)).ToSeq()));
        _ = await Expect.FailReasonAsync(store.Run(Slice(data.Length, 1)), StorageReason.RangeNotSatisfiable);
    }

    [Theory]
    [InlineData(-1, 1)]
    [InlineData(0, 0)]
    [InlineData(1, -1)]
    public async Task InvalidRangesAreRejectedBeforeOpeningEvenAMissingObject(long offset, long length) {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Read("missing", static (_, _) => IO.pure(unit), new BlobRead.Range(offset, length))), StorageReason.RangeNotSatisfiable);
    }

    [Fact]
    public async Task AWriteFromAnOldRevisionCannotReplaceOrDeleteTheNewContent() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        BlobTarget.Named target = new("cover");
        (StorageReason replace, StorageReason delete) = await StaleConditionsAsync(address);
        _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("old"u8.ToArray()))).RunAsync(token);
        Precondition match = new Precondition.Matching(Assert.Single((await store.Run(Blob.Head(target.Key)).RunAsync(token)).ToSeq()).Revision);
        _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("new"u8.ToArray()))).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, new BlobSource.Bytes("stale"u8.ToArray()), when: match)), replace);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Delete(target.Key, match)), delete);

        Option<byte[]> digest = await store.Run(Blob.Read(target.Key, static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead.Verified())).RunAsync(token);
        Assert.Equal(SHA256.HashData("new"u8), Assert.Single(digest.ToSeq()));
    }
}

public sealed class FolderBlobTests(Fixtures fixtures) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => new FolderAddress(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());

    [Theory]
    [InlineData("../other")]
    [InlineData("book/../other")]
    [InlineData("book//other")]
    [InlineData("book/other.meta")]
    [InlineData("book/.tmp/other")]
    [InlineData("book\\other")]
    [InlineData("book/ other ")]
    public async Task ABlobKeyCannotEscapeItsRootOrAliasAnotherFile(string key) {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes("x"u8.ToArray()))), StorageReason.Invalid);
    }

    [Fact]
    public async Task AFaultAfterTheLastBlockPreservesBothThePreviousBytesAndTheirWriteRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        BlobTarget.Named target = new("frame");
        Revision prior;
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("before"u8.ToArray()))).RunAsync(token);
            prior = Assert.Single((await store.Run(Blob.Head(target.Key)).RunAsync(token)).ToSeq()).Revision;
            BlobSource.Writer interrupted = new(stream => IO.liftVAsync(async env => {
                await stream.WriteAsync("failed"u8.ToArray(), env.Token).ConfigureAwait(false);
                return unit;
            }).Bind(static _ => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, nameof(BlobSource.Writer)))));
            _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, interrupted, when: new Precondition.Matching(prior))), StorageReason.Unavailable);
        }

        Assert.Equal("before", await File.ReadAllTextAsync(Path.Join(address.Root.To(), target.Key), token));
        await using Store reader = await address.Open(Now).RunAsync(token);
        Assert.True(await reader.Run(Blob.Delete(target.Key, new Precondition.Matching(prior))).RunAsync(token));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(4)]
    [InlineData(5)]
    public async Task VerifiedReadsCheckTheWholeObjectAfterTheConsumerStops(int consumed) {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("safe"u8.ToArray()))).RunAsync(token);
        string path = Path.Join(address.Root.To(), "file");
        DateTime written = File.GetLastWriteTimeUtc(path);
        await File.WriteAllBytesAsync(path, "lost"u8.ToArray(), token);
        File.SetLastWriteTimeUtc(path, written);

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", (_, stream) =>
            IO.liftVAsync(env => stream.ReadAtLeastAsync(new byte[consumed], consumed, throwOnEndOfStream: false, env.Token)), new BlobRead.Verified())),
            StorageReason.Corrupt);
    }

    [Fact]
    public async Task AConsumerThatFailsAfterWritingIsNeverReplayedIntoItsDestination() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(2)))).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("part"u8.ToArray()))).RunAsync(token);
        await using MemoryStream destination = new();

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", (_, stream) => IO.liftAsync(env => stream.CopyToAsync(destination, env.Token).ToUnit())
            .Bind(static _ => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, nameof(destination)))))), StorageReason.Unavailable);
        Assert.Equal("part"u8.ToArray(), destination.ToArray());
    }

    [Fact]
    public async Task ARetryPolicyCannotInvokeAWriterTwiceAfterItEmitsBytes() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        Atom<int> calls = Atom(0);
        BlobSource.Writer source = new(stream => (
            from count in calls.SwapIO(static n => n + 1)
            from emitted in IO.lift(() => stream.WriteByte(1))
            select count).Bind(static count => IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, count))));

        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named("file"), source)), StorageReason.Unavailable);
        Assert.Equal(1, calls.Value);
        Assert.True((await store.Run(Blob.Head("file")).RunAsync(token)).IsNone);
    }

    [Fact]
    public async Task AReadRefusedAtTheEndOfFileReleasesTheFileItsSiblingReadOpened() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("first"), new BlobSource.Bytes("one"u8.ToArray()))).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("second"), new BlobSource.Bytes("two"u8.ToArray()))).RunAsync(token);
        Operation<Option<Unit>> opened = Blob.Read("first", static (_, _) => IO.pure(unit));
        Operation<Option<Unit>> refused = Blob.Read("second", static (_, _) => IO.pure(unit), new BlobRead.Range("two"u8.Length));

        _ = await Expect.FailReasonAsync(store.Run(Operation.Apply(opened.Map<Func<Option<Unit>, Option<Unit>>>(static _ => static held => held), refused).As()),
            StorageReason.RangeNotSatisfiable);
        Assert.Null(Record.Exception(() => new FileStream(Path.Join(address.Root.To(), "first"), FileMode.Open, FileAccess.ReadWrite, FileShare.None).Dispose()));
    }

    [Fact]
    public async Task AContentAddressOccupiedByUnrelatedBytesCannotCountAsADeduplicationHit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        byte[] original = "report"u8.ToArray();
        string digest = Convert.ToHexStringLower(SHA256.HashData(original));
        string directory = Directory.CreateDirectory(Path.Join(address.Root.To(), "objects")).FullName;
        string collision = Path.Join(directory, digest);
        await File.WriteAllTextAsync(collision, "broken", token);
        await using Store store = await address.Open(Now).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes(original))), StorageReason.Corrupt);
        Assert.Equal("broken", await File.ReadAllTextAsync(collision, token));
    }
}
