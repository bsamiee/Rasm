using System.Buffers;
using System.IO.Pipelines;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using Rasm.Storage.Caching;
using Rasm.Storage.Files;
using Rasm.Storage.Remote;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Storage.Tests.Files;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Remote;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteStageTests(Fixtures fixtures) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        FolderAddress folder = await fixtures.FolderAsync();
        RemoteAddress endpoint = await Wire.ListenAsync(fixtures, async context => {
            _ = await folder.Use(StoreTests.FixedTime, target => RemoteCatalog.Empty.Handle(target, context.Request.BodyReader, context.Response.BodyWriter))
                .RunAsync(context.RequestAborted).ConfigureAwait(false);
        }, RemoteCatalog.Empty);
        return (endpoint, (key, bytes) => File.WriteAllBytesAsync(Path.Join(folder.Root.To(), key), bytes, TestContext.Current.CancellationToken));
    }
}

public sealed class RemoteTests(Fixtures fixtures) : BlobTests(async now => await Wire.ServeAsync(fixtures, await fixtures.FolderAsync(), now, RemoteCatalog.Empty)) {
    [Fact]
    public void AWireNameBelongsToOneTypeUntilThatTypeIsRenamed() {
        StoreCodec<Movement>.MsgPack movements = new();
        StoreCodec<Position>.MsgPack positions = new();
        RemoteCatalog catalog = RemoteCatalog.Empty.WithType("entry", movements).ThrowIfFail();

        Assert.Equal("entry", Expect.FailedReason(catalog.WithType("entry", positions), StorageReason.Taken).Subject);
        _ = Expect.FailedReason(catalog.WithType(" ", movements), StorageReason.Invalid);
        RemoteCatalog renamed = catalog.WithType("delta", movements).Bind(next => next.WithType("entry", positions)).ThrowIfFail();
        _ = Expect.FailedReason(renamed.WithType("delta", positions), StorageReason.Taken);
        _ = Expect.FailedReason(catalog.WithType("entry", positions), StorageReason.Taken);
    }

    [Fact]
    public async Task TheHandshakeDistinguishesWatchingFromFollowingAndReadingFromPresigning() {
        StoreAddress folder = await AddressAsync();
        RemoteAddress memory = await Wire.ServeAsync(fixtures, new MemoryAddress(8), Now, RemoteCatalog.Empty);
        await using Store files = await folder.Open(Now).RunTestAsync();
        await using Store cache = await memory.Open(Now).RunTestAsync();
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
        FolderAddress folder = await fixtures.FolderAsync();
        await File.WriteAllBytesAsync(Path.Join(folder.Root.To(), "image"), Encoding.UTF8.GetBytes(stored), token);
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
        FolderAddress folder = await fixtures.FolderAsync();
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
        Assert.Equal("only", await File.ReadAllTextAsync(Path.Join(folder.Root.To(), "first"), token));
        BlobMeta found = Assert.Single((await client.Run(Blob.Head("first")).RunAsync(token)).ToSeq());
        Assert.Equal("only"u8.Length, found.ByteCount);
        Assert.Equal(4, requests.Value);
    }

    [Fact]
    public async Task AStreamingCommandCannotSneakIntoABatchBehindAValidWrite() {
        await using Store client = await OpenAsync();
        Operation<WriteOutcome<FileReceipt>> put = Blob.Write(new BlobTarget.Named("item"), new BlobSource.Bytes("x"u8.ToArray()));
        Operation<Option<long>> read = Blob.Read("item", static (meta, _) => IO.pure(meta.ByteCount));
        Operation<Option<long>> batch = Operation.Apply(put.Map<Func<Option<long>, Option<long>>>(static _ => static size => size), read).As().In(new Scope.Batch());

        _ = Expect.FailedReason(client.Check(batch), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(client.Run(batch), StorageReason.Unsupported);
        Assert.Equal(None, await client.Run(Blob.Head("item")).RunTestAsync());
    }

    [Fact(Timeout = 30000)]
    public async Task AStreamSpanningMultiplePipeWindowsKeepsItsFinalShortChunkInBothDirections() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress address = await fixtures.FolderAsync();
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, Now, RemoteCatalog.Empty);
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        byte[] data = new byte[3 * PipeOptions.Default.PauseWriterThreshold + 17];
        new Random(19).NextBytes(data);
        BlobSource.Writer source = new(stream => IO.liftVAsync(async env => {
            await stream.WriteAsync(data, env.Token).ConfigureAwait(false);
            return unit;
        }));
        WriteOutcome<FileReceipt> written = await client.Run(Blob.Write(new BlobTarget.Named("render"), source)).RunAsync(token);
        Assert.Equal(data, await File.ReadAllBytesAsync(Path.Join(address.Root.To(), "render"), token));
        Revision revision = Assert.Single(written.Value.Revision.ToSeq());
        Option<byte[]> hash = await client.Run(Blob.Read("render", static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead(Verified: true), revision)).RunAsync(token);
        Assert.Equal(SHA256.HashData(data), Assert.Single(hash.ToSeq()));
    }

    [Fact(Timeout = 15000)]
    public async Task ARefusalAfterTheFirstChunkClosesTheSourceBeforeReturningTheServerReason() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RemoteAddress endpoint = await Wire.ListenAsync(fixtures, static async context => {
            PipeReader input = context.Request.BodyReader;
            Frame reply = await Frame.Read(input, RemoteLimits.Default).RunAsync(context.RequestAborted) switch {
                Frame.Hello => new Frame.Welcome(StoreCapabilities.Blobs, [], RemoteLimits.Default),
                Frame.Open { Stream: StreamRequest.WriteBlob { Target: BlobTarget.Named target } }
                    when await Frame.Read(input, RemoteLimits.Default).RunAsync(context.RequestAborted) is Frame.Chunk
                    => new Frame.Closed([new Refusal(StorageReason.Full, target.Key, None)]),
                Frame.Welcome or Frame.Run or Frame.Ran or Frame.Open or Frame.Chunk or Frame.Noticed or Frame.Closed or Frame.UploadCommitted
                    => throw new InvalidDataException(),
            };
            _ = await reply.Written(context.Response.BodyWriter).RunAsync(context.RequestAborted);
        }, RemoteCatalog.Empty);
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        Pipe source = new();
        await using Stream producer = source.Writer.AsStream();
        await producer.WriteAsync("unfinished"u8.ToArray(), token);
        BlobTarget.Named target = new("render");
        BlobSource upload = BlobSource.Reading(() => IO.lift(() => source.Reader.AsStream()));

        Error error = await client.Run(Blob.Write(target, upload)).RequireFailureAsync();

        Assert.Equal(WriteDisposition.NotStarted, Assert.IsType<StorageFailure>(error).Disposition);
        Assert.True(StorageReason.Full.IsCauseOf(error));
        Assert.Equal(target.Key, error.Single<Fault<StorageReason>>().Subject);
        Assert.True((await source.Writer.FlushAsync(token)).IsCompleted);
    }

    [Theory(Timeout = 15000)]
    [InlineData(-1)]
    [InlineData(1)]
    [InlineData(0)]
    public async Task NeitherAMismatchedCommitNorDataAfterItCanReplaceAStoredBlob(int discrepancy) {
        CancellationToken token = TestContext.Current.CancellationToken;
        FolderAddress folder = await fixtures.FolderAsync();
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, folder, Now, RemoteCatalog.Empty);
        await using Store store = await endpoint.Open(Now).RunAsync(token);
        BlobTarget.Named target = new("render");
        WriteOutcome<FileReceipt> original = await store.Run(Blob.Write(target, new BlobSource.Bytes("original"u8.ToArray()))).RunAsync(token);
        Precondition.Matching match = new(Assert.Single(original.Value.Revision.ToSeq()));
        Frame.Chunk chunk = new("partial"u8.ToArray());
        Frame[] frames = [
            new Frame.Open(new StreamRequest.WriteBlob(target, new BlobHeaders(), match), RemoteLimits.Default),
            chunk,
            new Frame.UploadCommitted(chunk.Bytes.Length + discrepancy),
            .. discrepancy is 0 ? Seq(chunk) : [],
        ];
        using ByteArrayContent body = new([.. frames.SelectMany(frame => Frame.Serializer.Serialize(in frame, token))]);
        body.Headers.ContentType = Frame.Media;
        using HttpClient peer = new() { DefaultRequestVersion = HttpVersion.Version20, DefaultVersionPolicy = HttpVersionPolicy.RequestVersionExact };
        using HttpResponseMessage response = await peer.PostAsync(endpoint.Endpoint, body, token);
        _ = response.EnsureSuccessStatusCode();
        Frame.Closed refusal = Assert.IsType<Frame.Closed>(Frame.Serializer.Deserialize<Frame>(await response.Content.ReadAsByteArrayAsync(token), token));

        Assert.Equal(discrepancy is 0 ? StorageReason.Unreadable : StorageReason.Corrupt, Assert.Single(refusal.Refusals).Reason);
        Assert.Equal("original", await File.ReadAllTextAsync(Path.Join(folder.Root.To(), target.Key), token));
        Assert.True(await store.Run(Blob.Delete(target.Key, match)).RunAsync(token));
    }

    [Fact]
    public async Task BatchRepliesKeepTheirCommandPositionsAcrossAMissingMiddleValue() {
        await using Store client = await OpenAsync();
        _ = await client.Run(Blob.Write(new BlobTarget.Named("one"), new BlobSource.Bytes("1"u8.ToArray()))).RunTestAsync();
        _ = await client.Run(Blob.Write(new BlobTarget.Named("two"), new BlobSource.Bytes("22"u8.ToArray()))).RunTestAsync();
        Operation<Seq<Option<BlobMeta>>> batch = Seq("two", "missing", "one").Traverse(Blob.Head).As().In(new Scope.Batch());
        Seq<Option<BlobMeta>> result = await client.Run(batch).RunTestAsync();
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
