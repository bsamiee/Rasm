using System.Security.Cryptography;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

public sealed class FolderDocumentTests(Fixtures fixtures) : DocumentTests {
    protected override async ValueTask<StoreAddress> AddressAsync()
        => new FolderAddress(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());
}

public abstract class BlobTests {
    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task AStoredCopyOverridesOnlyNamedHeadersRegardlessOfMetadataKeyCase() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        BlobHeaders original = new("text/plain", "identity", Map(("owner", "old"), ("license", "private")));
        BlobHeaders changed = new("text/csv", Metadata: Map(("OWNER", "new")));
        _ = await store.Run(Blob.Write(new BlobTarget.Named("source"), new BlobSource.Bytes("a,b"u8.ToArray()), original)).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("copy"), new BlobSource.Stored("source"), changed)).RunAsync(token);
        _ = await store.Run(Blob.Delete("source")).RunAsync(token);

        BlobHeaders headers = Assert.Single((await store.Run(Blob.Head("copy")).RunAsync(token)).ToSeq()).Headers;
        Assert.Equal(Some("text/csv"), headers.ContentType);
        Assert.Equal(Some("identity"), headers.ContentEncoding);
        Assert.Equal(Map(("owner", "new"), ("license", "private")), toMap(headers.Metadata.Pairs.Map(static p => (p.Key.ToLowerInvariant(), p.Value))));
    }

    [Fact]
    public async Task ConcurrentContentAddressedWritesPublishOneObjectAndBothIdentifyItsRevision() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        await using Store left = await address.Open(now).RunAsync(token);
        await using Store right = await address.Open(now).RunAsync(token);
        byte[] data = "shared"u8.ToArray();
        Op<WriteOutcome<FileReceipt>> write = Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256), new BlobSource.Bytes(data));
        WriteOutcome<FileReceipt>[] results = await Task.WhenAll(left.Run(write).RunAsync(token).AsTask(), right.Run(write).RunAsync(token).AsTask());
        BlobMeta only = Assert.Single(await right.Run(Blob.List(new Page(Prefix: "objects/"))).RunAsync(token));

        _ = Assert.Single(results, static outcome => outcome.Deduplicated);
        Assert.All(results, outcome => {
            Assert.Equal(only.Key, outcome.Value.Key);
            Assert.Equal(Some(only.Revision), outcome.Value.Revision);
            Assert.Equal(SHA256.HashData(data), outcome.Value.Digest.Bytes.ToArray());
        });
    }

    [Fact]
    public async Task AContentAddressCannotSilentlyIgnoreAWriteCondition() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes("work"u8.ToArray()), when: new Precondition.Exists())), DataReason.Invalid);
    }

    [Fact]
    public async Task RangesStopAtTheRequestedBoundaryOrEofAndRefuseAnOffsetAtEof() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        byte[] data = RandomNumberGenerator.GetBytes(4097);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes(data))).RunAsync(token);
        Op<Option<byte[]>> Slice(long offset, long length) => Blob.Read("file", static (_, stream) => IO.liftAsync(async env => {
            using MemoryStream copy = new();
            await stream.CopyToAsync(copy, env.Token).ConfigureAwait(false);
            return copy.ToArray();
        }), new BlobRead.Range(offset, length));

        Assert.Equal(data[3..259], Assert.Single((await store.Run(Slice(3, 256)).RunAsync(token)).ToSeq()));
        Assert.Equal(data[^2..], Assert.Single((await store.Run(Slice(data.Length - 2, 5)).RunAsync(token)).ToSeq()));
        _ = await Expect.FailReasonAsync(store.Run(Slice(data.Length, 1)), DataReason.RangeNotSatisfiable);
    }

    [Fact]
    public async Task AWriteFromAnOldRevisionCannotReplaceOrDeleteTheNewContent() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        BlobTarget.Named target = new("cover");
        _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("old"u8.ToArray()))).RunAsync(token);
        Precondition match = new Precondition.Matching(Assert.Single((await store.Run(Blob.Head(target.Key)).RunAsync(token)).ToSeq()).Revision);
        _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("new"u8.ToArray()), when: match)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, new BlobSource.Bytes("stale"u8.ToArray()), when: match)), DataReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Delete(target.Key, match)), DataReason.Conflict);

        Option<byte[]> digest = await store.Run(Blob.Read(target.Key, static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead.Verified())).RunAsync(token);
        Assert.Equal(SHA256.HashData("new"u8), Assert.Single(digest.ToSeq()));
    }
}

public sealed class FolderBlobTests(Fixtures fixtures) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync()
        => new FolderAddress(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());

    [Fact]
    public async Task VerifiedReadsDetectAContentChangeThatPreservesSizeAndTimestamp() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = Assert.IsType<FolderAddress>(await AddressAsync());
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.Named("file"), new BlobSource.Bytes("safe"u8.ToArray()))).RunAsync(token);
        string path = Path.Join(address.Root.To(), "file");
        DateTime written = File.GetLastWriteTimeUtc(path);
        await File.WriteAllBytesAsync(path, "lost"u8.ToArray(), token);
        File.SetLastWriteTimeUtc(path, written);

        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("file", static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead.Verified())), DataReason.Corrupt);
    }
}
