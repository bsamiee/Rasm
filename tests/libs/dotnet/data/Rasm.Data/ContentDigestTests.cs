using System.IO.Hashing;
using System.Security.Cryptography;
using System.Text;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class ContentDigestTests {
    [Fact]
    public Task AShortReadHashesOnlyTheRequestedPrefixAndLeavesTheFollowingRecordUnread()
        => Gen.Byte.Array[1, 4096].Select(Gen.Byte.Array[1, 32], Gen.Int[1, 64]).SampleAsync(static async (payload, tail, split) => {
            CancellationToken token = TestContext.Current.CancellationToken;
            await using MemoryStream source = new([.. payload, .. tail]);
            await using DigestStream stream = new(source, DigestKind.Sha256, Some((long)payload.Length));
            await using MemoryStream copy = new();
            byte[] first = new byte[split];
            int count = stream.Read(first);
            copy.Write(first.AsSpan(0, count));
            await stream.CopyToAsync(copy, token);

            Assert.Equal(payload, copy.ToArray());
            Assert.Equal(SHA256.HashData(payload), stream.Digest.Bytes.ToArray());
            Assert.Equal(payload.Length, source.Position);
        });

    [Fact]
    public async Task AnEmptyBufferDoesNotVerifyTheDigestButPrematureEofDoes() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ContentDigest expected = ContentDigest.From(DigestKind.Sha256, SHA256.HashData("entire"u8)).ThrowIfFail();
        await using DigestStream stream = new(new MemoryStream("entir"u8.ToArray()), DigestKind.Sha256, expected: expected);
        _ = await stream.ReadAsync(Memory<byte>.Empty, token);
        _ = await Expect.FailReasonAsync(IO.liftAsync(async env => {
            await stream.CopyToAsync(Stream.Null, env.Token).ConfigureAwait(false);
            return unit;
        }), DataReason.Corrupt);
    }

    [Fact]
    public async Task AReadAtTheBoundaryVerifiesTheDigestWithoutTouchingTheNextRecord() {
        await using LeaseStream source = new();
        ContentDigest expected = ContentDigest.From(DigestKind.Sha256, SHA256.HashData("nonempty"u8)).ThrowIfFail();
        await using DigestStream stream = new(source, DigestKind.Sha256, Some(0L), expected);
        _ = await Expect.FailReasonAsync(IO.liftAsync(async env =>
            await stream.ReadAsync(new byte[1], env.Token).ConfigureAwait(false)), DataReason.Corrupt);
        Assert.Equal(0, source.Reads);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnOversizedWriteConsumesNeitherTheRemainingByteNorTheDigest(bool asynchronous) {
        await using MemoryStream destination = new();
        await using DigestStream stream = new(destination, DigestKind.Sha256, Some(2L));
        stream.Write("a"u8);
        _ = await Expect.FailReasonAsync(asynchronous
            ? IO.liftAsync(async env => {
                await stream.WriteAsync("xx"u8.ToArray(), env.Token).ConfigureAwait(false);
                return unit;
            })
            : IO.lift(() => stream.Write("xx"u8)), DataReason.Invalid);
        await stream.WriteAsync("b"u8.ToArray(), TestContext.Current.CancellationToken);
        Assert.Equal("ab"u8.ToArray(), destination.ToArray());
        Assert.Equal(SHA256.HashData("ab"u8), stream.Digest.Bytes.ToArray());
    }

    [Theory]
    [InlineData(false, 1)]
    [InlineData(true, 0)]
    public async Task ConcurrentDisposalsReleaseOnlyAnOwnedLease(bool leaveOpen, int releases) {
        await using LeaseStream lease = new();
        await using (DigestStream stream = new(lease, DigestKind.Sha256, leaveOpen: leaveOpen)) {
            _ = await Fixtures.TogetherAsync(
                () => IO.lift(stream.Dispose).RunAsync(TestContext.Current.CancellationToken).AsTask(),
                async () => {
                    await stream.DisposeAsync();
                    return unit;
                });
        }

        Assert.Equal(releases, lease.Releases);
    }

    [Fact]
    public void AContentIdPreservesTheNetworkByteOrderOfTheHash()
        => Gen.Byte.Array[1, 128].Sample(static bytes => {
            UInt128 hash = XxHash128.HashToUInt128(bytes);
            Assert.Equal(XxHash128.Hash(bytes), hash.Id.ToByteArray(bigEndian: true));
        });

    [Fact]
    public void MovingAUtf8BoundaryChangesTheKeyEvenWhenTheConcatenatedBytesAreIdentical()
        => Gen.Char['\u0080', '\uD7FF'].Array[1, 32].Sample(characters => {
            string value = new(characters);
            UInt128 key = ContentKeys.Of("row", hash => hash.Text(value).Text("x"));
            Assert.Equal(ContentKeys.Of("row", hash => hash.Bytes(Encoding.UTF8.GetBytes(value)).Bytes("x"u8)), key);
            Assert.NotEqual(ContentKeys.Of("row", hash => hash.Text(value + "x").Text("")), key);
            Assert.NotEqual(ContentKeys.Of("rows", hash => hash.Text(value).Text("x")), key);
        });

    [Fact]
    public void SignedZerosAndNaNPayloadsShareKeysWithoutCollapsingDistinctNumbers()
        => Gen.Long[1, (1L << 52) - 1].Sample(payload => {
            static UInt128 Key(double value) => ContentKeys.Of("value", hash => hash.Number(value));
            Assert.Equal(Key(0d), Key(-0d));
            Assert.Equal(Key(double.NaN), Key(BitConverter.Int64BitsToDouble(0x7ff0_0000_0000_0000L | payload)));
            Assert.NotEqual(Key(0d), Key(double.NaN));
            Assert.NotEqual(Key(payload), Key(-payload));
        });

    private sealed class LeaseStream : MemoryStream {
        private int _releases;
        private int _reads;

        public int Releases => Volatile.Read(ref _releases);

        public int Reads => Volatile.Read(ref _reads);

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
            _ = Interlocked.Increment(ref _reads);
            return base.ReadAsync(buffer, cancellationToken);
        }

        protected override void Dispose(bool disposing) {
            _ = Interlocked.Increment(ref _releases);
            base.Dispose(disposing);
        }
    }
}
