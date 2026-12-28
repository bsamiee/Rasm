using System.Buffers;
using System.IO.Pipelines;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using Rasm.Storage.Caching;
using Rasm.Storage.Files;
using Rasm.Storage.Remote;
using Rasm.Storage.Tests.Contracts;
using Rasm.Storage.Tests.Files;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Remote;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteStageTests(Fixtures fixtures) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress folder = new(FolderPath.From(root.FullName).ThrowIfFail());
        RemoteAddress endpoint = await Wire.ListenAsync(fixtures, async context => {
            _ = await folder.Use(Now, target => RemoteCatalog.Empty.Handle(target, context.Request.BodyReader, context.Response.BodyWriter))
                .RunAsync(context.RequestAborted).ConfigureAwait(false);
        }, RemoteCatalog.Empty);
        return (endpoint, (key, bytes) => File.WriteAllBytesAsync(Path.Join(root.FullName, key), bytes, TestContext.Current.CancellationToken));
    }
}

public sealed class RemoteTests(Fixtures fixtures) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        return await Wire.ServeAsync(fixtures, address, Now, RemoteCatalog.Empty);
    }

    [Fact]
    public async Task TheHandshakeDistinguishesWatchingFromFollowingAndReadingFromPresigning() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress folder = await AddressAsync();
        RemoteAddress memory = await Wire.ServeAsync(fixtures, new MemoryAddress(8), Now, RemoteCatalog.Empty);
        await using Store files = await folder.Open(Now).RunAsync(token);
        await using Store cache = await memory.Open(Now).RunAsync(token);
        Operation<Source<ChangeNotice>> watch = ChangeNotice.Watch("drafts");

        _ = files.Check(watch).ThrowIfFail();
        _ = Expect.FailedReason(cache.Check(watch), StorageReason.Unsupported);
        _ = Expect.FailedReason(files.Check(ChangeNotice.Follow("observer", ["drafts"])), StorageReason.Unsupported);
        _ = Expect.FailedReason(files.Check(ChangeNotice.Publish("drafts", "change")), StorageReason.Unsupported);
        _ = Expect.FailedReason(files.Check(Blob.Presign("item", PresignMethod.Get, NodaTime.Duration.FromMinutes(1))), StorageReason.Unsupported);
    }

    [Theory(Timeout = 15000)]
    [InlineData("", "", false)]
    [InlineData("image", "ima", true)]
    [InlineData("image", "images", true)]
    public async Task ADownloadRequiresTheDeclaredByteCountAndAnEndOfStreamFrame(string stored, string sent, bool closed) {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        await File.WriteAllBytesAsync(Path.Join(root.FullName, "image"), Encoding.UTF8.GetBytes(stored), token);
        FolderAddress folder = new(FolderPath.From(root.FullName).ThrowIfFail());
        Store target = await fixtures.OwnAsync(folder.Open(Now));
        RemoteAddress endpoint = await Wire.ListenAsync(fixtures, async context => {
            Pipe response = new(new PipeOptions(pauseWriterThreshold: 1, resumeWriterThreshold: 1));
            ValueTask<Unit> serving = RemoteCatalog.Empty.Handle(target, context.Request.BodyReader, response.Writer).RunAsync(context.RequestAborted);
            ReadResult acknowledgement = await response.Reader.ReadAsync(context.RequestAborted);
            byte[] frame = acknowledgement.Buffer.ToArray();
            response.Reader.AdvanceTo(acknowledgement.Buffer.End);
            await response.Reader.CompleteAsync();
            await context.Response.Body.WriteAsync(frame, context.RequestAborted);
            _ = await when(Frame.Serializer.Deserialize<Frame>(frame, context.RequestAborted) is Frame.Ran { Values: [Reply.Blobs] },
                Frame.WriteChunks(Encoding.UTF8.GetBytes(sent), context.Response.BodyWriter)
                    .Bind(open => when(open && closed, new Frame.Closed([]).Written(context.Response.BodyWriter).Map(unit)).As()))
                .As().RunAsync(context.RequestAborted);
            _ = await serving;
            await response.Writer.CompleteAsync();
        }, RemoteCatalog.Empty);

        await using Store client = await endpoint.Open(Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(client.Run(Blob.Read("image", static (_, stream) =>
            IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)))), closed ? StorageReason.Corrupt : StorageReason.Unavailable);
    }

    [Fact(Timeout = 15000)]
    public async Task LosingTheReplyAllowsRetryOfTheReadButNeverTheConditionalCreate() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress folder = new(FolderPath.From(root.FullName).ThrowIfFail());
        Store target = await fixtures.OwnAsync(folder.Open(Now));
        Atom<int> requests = Atom(0);
        RemoteAddress endpoint = await Wire.ListenAsync(fixtures, async context => {
            bool loseReply = requests.Swap(static count => count + 1) is 2 or 3;
            await using MemoryStream reply = new();
            PipeWriter output = PipeWriter.Create(reply, new StreamPipeWriterOptions(leaveOpen: true));
            _ = await RemoteCatalog.Empty.Handle(target, context.Request.BodyReader, output).RunAsync(context.RequestAborted);
            await output.CompleteAsync();
            context.Response.StatusCode = (int)(loseReply ? HttpStatusCode.ServiceUnavailable : HttpStatusCode.OK);
            await context.Response.Body.WriteAsync(loseReply ? ReadOnlyMemory<byte>.Empty : reply.ToArray(), context.RequestAborted);
        }, RemoteCatalog.Empty);
        await using Store client = await endpoint.Open(Now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        Operation<WriteOutcome<FileReceipt>> create = Blob.Write(new BlobTarget.Named("first"), new BlobSource.Bytes("only"u8.ToArray()), when: new Precondition.Absent());

        Error lost = await client.Run(create).RequireFailureAsync();
        Assert.Equal(WriteDisposition.Unknown, Assert.IsType<StorageFailure>(lost).Disposition);
        Assert.True(StorageReason.Unavailable.IsCauseOf(lost));
        Assert.Equal(2, requests.Value);
        Assert.Equal("only", await File.ReadAllTextAsync(Path.Join(root.FullName, "first"), token));
        BlobMeta found = Assert.Single((await client.Run(Blob.Head("first")).RunAsync(token)).ToSeq());
        Assert.Equal("only"u8.Length, found.ByteCount);
        Assert.Equal(4, requests.Value);
    }

    [Fact]
    public async Task AStreamingCommandCannotSneakIntoABatchBehindAValidWrite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress endpoint = await AddressAsync();
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        Operation<WriteOutcome<FileReceipt>> put = Blob.Write(new BlobTarget.Named("item"), new BlobSource.Bytes("x"u8.ToArray()));
        Operation<Option<long>> read = Blob.Read("item", static (meta, _) => IO.pure(meta.ByteCount));
        Operation<Option<long>> batch = Operation.Apply(put.Map<Func<Option<long>, Option<long>>>(static _ => static size => size), read).As().In(new Scope.Batch());

        _ = Expect.FailedReason(client.Check(batch), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(client.Run(batch), StorageReason.Unsupported);
        Assert.Equal(None, await client.Run(Blob.Head("item")).RunAsync(token));
    }

    [Fact(Timeout = 30000)]
    public async Task AStreamSpanningMultiplePipeWindowsKeepsItsFinalShortChunkInBothDirections() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, Now, RemoteCatalog.Empty);
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        byte[] data = new byte[3 * PipeOptions.Default.PauseWriterThreshold + 17];
        new Random(19).NextBytes(data);
        BlobSource.Writer source = new(stream => IO.liftVAsync(async env => {
            await stream.WriteAsync(data, env.Token).ConfigureAwait(false);
            return unit;
        }));
        WriteOutcome<FileReceipt> written = await client.Run(Blob.Write(new BlobTarget.Named("render"), source)).RunAsync(token);
        Assert.Equal(data, await File.ReadAllBytesAsync(Path.Join(folder.FullName, "render"), token));
        Revision revision = Assert.Single(written.Value.Revision.ToSeq());
        Option<byte[]> hash = await client.Run(Blob.Read("render", static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead(Verified: true), revision)).RunAsync(token);
        Assert.Equal(SHA256.HashData(data), Assert.Single(hash.ToSeq()));
    }

    [Fact]
    public async Task BatchRepliesKeepTheirCommandPositionsAcrossAMissingMiddleValue() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress endpoint = await AddressAsync();
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        _ = await client.Run(Blob.Write(new BlobTarget.Named("one"), new BlobSource.Bytes("1"u8.ToArray()))).RunAsync(token);
        _ = await client.Run(Blob.Write(new BlobTarget.Named("two"), new BlobSource.Bytes("22"u8.ToArray()))).RunAsync(token);
        Operation<Seq<Option<BlobMeta>>> batch = Seq("two", "missing", "one").Traverse(Blob.Head).As().In(new Scope.Batch());
        Seq<Option<BlobMeta>> result = await client.Run(batch).RunAsync(token);
        Assert.Equal(Seq(Some(2L), Option<long>.None, Some(1L)), result.Map(static item => item.Map(static meta => meta.ByteCount)));
    }

    public static TheoryData<HttpStatusCode, StorageReason> Statuses
        => new() {
            { HttpStatusCode.Forbidden, StorageReason.AccessDenied },
            { HttpStatusCode.Unauthorized, StorageReason.AccessDenied },
            { HttpStatusCode.TooManyRequests, StorageReason.Throttled },
            { HttpStatusCode.RequestTimeout, StorageReason.Unavailable },
            { HttpStatusCode.BadGateway, StorageReason.Unavailable },
            { HttpStatusCode.Conflict, StorageReason.Invalid },
            { HttpStatusCode.OK, StorageReason.Unreadable },
        };

    [Theory]
    [MemberData(nameof(Statuses), DisableDiscoveryEnumeration = true)]
    public async Task AFailedHandshakeDistinguishesRetryableTransportErrorsFromRefusalsAndMalformedFrames(HttpStatusCode status, StorageReason reason) {
        RemoteAddress address = await Wire.ListenAsync(fixtures, context => {
            context.Response.StatusCode = (int)status;
            return context.Response.Body.WriteAsync(new byte[] { 0xc1 }, context.RequestAborted).AsTask();
        }, RemoteCatalog.Empty);
        _ = await Expect.FailReasonAsync(address.Open(Now), reason);
    }
}
