using System.IO.Pipelines;
using System.Net;
using System.Security.Cryptography;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Remote;
using Rasm.Data.Tests.Contracts;
using Rasm.Data.Tests.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Remote;

public sealed class RemoteTests(Fixtures fixtures) : BlobTests {
    private static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));

    protected override async ValueTask<StoreAddress> AddressAsync() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        Store target = await fixtures.TakeAsync(address.Open(Now).Map(static store => new Fixture<Store>(store, _ => IO.liftVAsync(async _ => {
            await store.DisposeAsync().ConfigureAwait(false);
            return unit;
        }))));
        return await fixtures.TakeAsync(Wire.Serve(target, RemoteCatalog.Empty));
    }

    [Fact(Timeout = 30000)]
    public async Task AStreamSpanningMultiplePipeWindowsKeepsItsFinalShortChunkInBothDirections() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        await using Store target = await address.Open(Now).RunAsync(token);
        RemoteAddress endpoint = await fixtures.TakeAsync(Wire.Serve(target, RemoteCatalog.Empty));
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        byte[] data = new byte[3 * PipeOptions.Default.PauseWriterThreshold + 17];
        new Random(19).NextBytes(data);
        BlobSource.Writer source = new(stream => IO.liftVAsync(async env => {
            await stream.WriteAsync(data, env.Token).ConfigureAwait(false);
            return unit;
        }));
        _ = await client.Run(Blob.Write(new BlobTarget.Named("render"), source)).RunAsync(token);
        Assert.Equal(data, await File.ReadAllBytesAsync(Path.Join(folder.FullName, "render"), token));
        Option<byte[]> hash = await client.Run(Blob.Read("render", static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)),
            new BlobRead.Verified())).RunAsync(token);
        Assert.Equal(SHA256.HashData(data), Assert.Single(hash.ToSeq()));
    }

    [Fact]
    public async Task BatchRepliesKeepTheirCommandPositionsAcrossAMissingMiddleValue() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress endpoint = await AddressAsync();
        await using Store client = await endpoint.Open(Now).RunAsync(token);
        _ = await client.Run(Blob.Write(new BlobTarget.Named("one"), new BlobSource.Bytes("1"u8.ToArray()))).RunAsync(token);
        _ = await client.Run(Blob.Write(new BlobTarget.Named("two"), new BlobSource.Bytes("22"u8.ToArray()))).RunAsync(token);
        Op<Seq<Option<BlobMeta>>> batch = Seq("two", "missing", "one").Traverse(Blob.Head).As().In(new Scope.Batch());
        Seq<Option<BlobMeta>> result = await client.Run(batch).RunAsync(token);
        Assert.Equal(Seq(Some(2L), Option<long>.None, Some(1L)), result.Map(static item => item.Map(static meta => meta.ByteCount)));
    }

    [Fact]
    public async Task HandshakeCapabilitiesRefuseUnsupportedWorkBeforeSendingAnyPartOfAPlan() {
        StoreAddress endpoint = await AddressAsync();
        await using Store client = await endpoint.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        Op<WriteOutcome<FileReceipt>> write = Blob.Write(new BlobTarget.Named("first"), new BlobSource.Bytes("data"u8.ToArray()));
        Op<Unit> mixed = (write, KeyValue.Scan("unsupported")).Apply(static (_, _) => unit).As();
        _ = Expect.FailedReason(client.Check(mixed), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(client.Run(mixed), DataReason.Unsupported);
        Assert.Equal(None, await client.Run(Blob.Head("first")).RunAsync(TestContext.Current.CancellationToken));
    }

    public static TheoryData<HttpStatusCode, DataReason> Statuses => new() {
        { HttpStatusCode.Forbidden, DataReason.AccessDenied },
        { HttpStatusCode.Unauthorized, DataReason.AccessDenied },
        { HttpStatusCode.TooManyRequests, DataReason.Throttled },
        { HttpStatusCode.RequestTimeout, DataReason.Unavailable },
        { HttpStatusCode.BadGateway, DataReason.Unavailable },
        { HttpStatusCode.Conflict, DataReason.Invalid },
        { HttpStatusCode.OK, DataReason.Unreadable },
    };

    [Theory]
    [MemberData(nameof(Statuses), DisableDiscoveryEnumeration = true)]
    public async Task AFailedHandshakeDistinguishesRetryableTransportErrorsFromRefusalsAndMalformedFrames(HttpStatusCode status, DataReason reason) {
        RemoteAddress address = await fixtures.TakeAsync(Wire.Listen(context => {
            context.Response.StatusCode = (int)status;
            return context.Response.Body.WriteAsync(new byte[] { 0xc1 }, context.RequestAborted).AsTask();
        }, RemoteCatalog.Empty));
        _ = await Expect.FailReasonAsync(address.Open(Now), reason);
    }
}
