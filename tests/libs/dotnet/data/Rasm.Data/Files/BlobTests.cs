using System.Security.Cryptography;
using CsCheck;
using Rasm.Data.Files;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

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
        _ = await Expect.FailReasonAsync(recovered.Run(Document.Delete("drafts", "page", new Precondition.Matching(pending))), DataReason.Conflict);
        Assert.True(await recovered.Run(Document.Delete("drafts", "page", new Precondition.Matching(committed))).RunAsync(token));
        Assert.False(File.Exists(page));
    }

    [Fact]
    public async Task AReadRacingASchemaChangeNeverPairsOneRevisionsSchemaWithAnothersPayload() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store writer = await address.Open(Now).RunAsync(token);
        await using Store reader = await address.Open(Now).RunAsync(token);
        EncodedBytes current = new(CodecKind.MsgPack, new byte[] { 0x01 });
        EncodedBytes future = new(CodecKind.MsgPack, new byte[] { 0x92, 0xc0, 0xc3 });
        _ = await writer.Run(Document.Put("drafts", "page", current, schemaVersion: 1)).RunAsync(token);
        async Task<Seq<Fin<Envelope<Stored<int>, Stored<EncodedBytes>>>>> ReadUntil(Task written, Seq<Fin<Envelope<Stored<int>, Stored<EncodedBytes>>>> seen)
            => await Expect.RunSafeAsync(reader.Run(Document.Get("drafts", "page", Number, 1))) is var read && written.IsCompleted
                ? seen.Add(read)
                : await ReadUntil(written, seen.Add(read));

        await Gen.Bool.SampleAsync(async upgraded => {
            Task<Revision> written = writer.Run(Document.Put("drafts", "page", upgraded ? future : current, schemaVersion: upgraded ? 2 : 1)).RunAsync(token).AsTask();
            Seq<Fin<Envelope<Stored<int>, Stored<EncodedBytes>>>> reads = await ReadUntil(written, []);
            _ = await written;
            Assert.All(reads, read => Assert.True(read.Match(
                Succ: envelope => envelope switch {
                    Envelope<Stored<int>, Stored<EncodedBytes>>.Decoded { Value.Value: 1 } => true,
                    Envelope<Stored<int>, Stored<EncodedBytes>>.Newer { Raw.Value: var raw } => raw.Bytes.Span.SequenceEqual(future.Bytes.Span),
                    _ => false,
                },
                Fail: DataReason.Contended.IsCauseOf), $"{read}"));
        }, iter: 64, threads: 1);
    }

    [Fact(Timeout = 30000)]
    public async Task ADirectoryMovedOntoAWatchedPrefixInvalidatesTheWatch() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        string drafts = Path.Join(address.Root.To(), "drafts");
        string parts = Directory.CreateDirectory(Path.Join(drafts, "parts")).FullName;
        string staged = Directory.CreateDirectory(Path.Join(address.Root.To(), "staged", "parts")).FullName;
        await File.WriteAllTextAsync(Path.Join(staged, "page.json"), "1", token);
        await using Store store = await address.Open(Now).RunAsync(token);
        Source<ChangeNotice> feed = await store.Run(ChangeNotice.Watch("drafts", "parts/")).RunAsync(token);
        TaskCompletionSource heard = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task pumping = IO.liftAsync(env => File.WriteAllTextAsync(Path.Join(parts, "probe"), nameof(heard), env.Token).ToUnit())
            .RepeatUntil(_ => heard.Task.IsCompleted)
            .RunAsync(token)
            .AsTask();

        Seq<ChangeNotice> notices = await feed.ReduceIO(Seq<ChangeNotice>(), (seen, notice) => (seen.IsEmpty, notice.Key) switch {
            (true, _) => from stopped in IO.lift(() => heard.TrySetResult())
                         from pumped in IO.liftAsync(() => pumping.ToUnit())
                         from moved in IO.lift(() => Directory.Move(parts, Path.Join(drafts, "archive")))
                         from placed in IO.lift(() => Directory.Move(staged, parts))
                         from fenced in IO.liftAsync(env => File.WriteAllTextAsync(Path.Join(parts, "fence"), nameof(heard), env.Token).ToUnit())
                         select Reduced.Continue(seen.Add(notice)),
            (false, "parts/fence") => IO.pure(Reduced.Done(seen.Add(notice))),
            _ => IO.pure(Reduced.Continue(seen.Add(notice))),
        }).RunAsync(token);
        Assert.Contains(notices, static notice => notice.Kind is ChangeKind.Invalidated);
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
        await using LiveView<Stored<Unit>> view = await ChangeNotice.Bind(store, Document.List("drafts"), "drafts", static row => row.Key,
            static row => Document.Put("drafts", row.Key, new EncodedBytes(CodecKind.Json, "3"u8.ToArray()), schemaVersion: row.SchemaVersion)
                .Map(static _ => unit)).RunAsync(token);

        _ = await Expect.FailReasonAsync(view.Apply(static row => row.Key is "b"
            ? Fault.Of(DataReason.Invalid, row.Key)
            : row with { SchemaVersion = 2 }), DataReason.Invalid);
        Assert.Equal("1", await File.ReadAllTextAsync(first, token));
        Assert.Equal("2", await File.ReadAllTextAsync(Path.Join(drafts.FullName, "b.json"), token));
        Assert.Equal(Seq(("a", Option<int>.None), ("b", Option<int>.None)), (await view.Read.RunAsync(token)).Map(static row => (row.Key, row.SchemaVersion)));
    }
}

public abstract class BlobTests() : ListingTests(
    static key => Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes("x"u8.ToArray())).Map(static _ => unit),
    static key => Blob.Delete(key),
    static page => Blob.List(page).Map(static rows => rows.Map(static row => row.Key))) {

    protected virtual Task<(DataReason Replace, DataReason Delete)> StaleConditionsAsync(StoreAddress address) => Task.FromResult((DataReason.Conflict, DataReason.Conflict));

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
            new BlobSource.Bytes("work"u8.ToArray()), when: new Precondition.Exists())), DataReason.Invalid);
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
        _ = await Expect.FailReasonAsync(store.Run(Slice(data.Length, 1)), DataReason.RangeNotSatisfiable);
    }

    [Theory]
    [InlineData(-1, 1)]
    [InlineData(0, 0)]
    [InlineData(1, -1)]
    public async Task InvalidRangesAreRejectedBeforeOpeningEvenAMissingObject(long offset, long length) {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Read("missing", static (_, _) => IO.pure(unit), new BlobRead.Range(offset, length))), DataReason.RangeNotSatisfiable);
    }

    [Fact]
    public async Task AWriteFromAnOldRevisionCannotReplaceOrDeleteTheNewContent() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        BlobTarget.Named target = new("cover");
        (DataReason replace, DataReason delete) = await StaleConditionsAsync(address);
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
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes("x"u8.ToArray()))), DataReason.Invalid);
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
            }).Bind(static _ => IO.fail<Unit>(Fault.Of(DataReason.Unavailable, nameof(BlobSource.Writer)))));
            _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, interrupted, when: new Precondition.Matching(prior))), DataReason.Unavailable);
        }

        Assert.Equal("before", await File.ReadAllTextAsync(Path.Join(address.Root.To(), target.Key), token));
        await using Store reader = await address.Open(Now).RunAsync(token);
        Assert.True(await reader.Run(Blob.Delete(target.Key, new Precondition.Matching(prior))).RunAsync(token));
    }

    [Fact]
    public async Task VerifiedReadsDetectAContentChangeThatPreservesSizeAndTimestamp() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("safe"u8.ToArray()))).RunAsync(token);
        string path = Path.Join(address.Root.To(), "file");
        DateTime written = File.GetLastWriteTimeUtc(path);
        await File.WriteAllBytesAsync(path, "lost"u8.ToArray(), token);
        File.SetLastWriteTimeUtc(path, written);

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead.Verified())), DataReason.Corrupt);
    }

    [Fact]
    public async Task AVerifiedReadOfExactlyTheRecordedLengthStillRejectsChangedContent() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("safe"u8.ToArray()))).RunAsync(token);
        string path = Path.Join(address.Root.To(), "file");
        DateTime written = File.GetLastWriteTimeUtc(path);
        await File.WriteAllBytesAsync(path, "lost"u8.ToArray(), token);
        File.SetLastWriteTimeUtc(path, written);

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", static (meta, stream) => IO.lift(() => new byte[meta.ByteCount])
            .Bind(bytes => IO.liftVAsync(env => stream.ReadExactlyAsync(bytes, env.Token).ToUnit()).Map(_ => bytes)),
            new BlobRead.Verified())), DataReason.Corrupt);
    }

    [Fact]
    public async Task AConsumerThatFailsAfterWritingIsNeverReplayedIntoItsDestination() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(2)))).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("part"u8.ToArray()))).RunAsync(token);
        await using MemoryStream destination = new();

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", (_, stream) => IO.liftAsync(env => stream.CopyToAsync(destination, env.Token).ToUnit())
            .Bind(static _ => IO.fail<Unit>(Fault.Of(DataReason.Unavailable, nameof(destination)))))), DataReason.Unavailable);
        Assert.Equal("part"u8.ToArray(), destination.ToArray());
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
            DataReason.RangeNotSatisfiable);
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
            new BlobSource.Bytes(original))), DataReason.Corrupt);
        Assert.Equal("broken", await File.ReadAllTextAsync(collision, token));
    }
}
