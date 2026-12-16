using System.IO.Hashing;
using System.Security.Cryptography;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class ContentDigestTests {
    [Fact]
    public Task AShortReadHashesOnlyTheRequestedPrefixAndLeavesTheFollowingRecordUnread()
        => Gen.Select(Gen.Byte.Array[1, 4096], Gen.Byte.Array[1, 32], Gen.Int[1, 64]).SampleAsync(async (payload, tail, split) => {
            CancellationToken token = TestContext.Current.CancellationToken;
            using MemoryStream source = new([.. payload, .. tail]);
            await using DigestStream stream = new(source, DigestKind.Sha256, Some((long)payload.Length));
            using MemoryStream copy = new();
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
    public void ContentKeysFrameUtf8ByByteLengthAndCanonicalizeIeeeEquivalents()
        => Gen.Select(Gen.String[Gen.Char.AlphaNumeric, 0, 32], Gen.Long[1, (1L << 52) - 1], Gen.Bool).Sample((suffix, payload, zero) => {
            string field = $"名{suffix}";
            double number = zero ? -0d : BitConverter.Int64BitsToDouble(0x7ff0_0000_0000_0000L | payload);
            using MemoryStream record = new();
            using BinaryWriter writer = new(record);
            writer.Write(1);
            writer.Write((byte)'s');
            writer.Write(System.Text.Encoding.UTF8.GetByteCount(field));
            writer.Write(field.ToCharArray());
            writer.Write(zero ? 0d : double.NaN);

            Assert.Equal(XxHash128.HashToUInt128(record.ToArray()), ContentKeys.Of("s", hash => hash.Text(field).Number(number)));
        });
}
