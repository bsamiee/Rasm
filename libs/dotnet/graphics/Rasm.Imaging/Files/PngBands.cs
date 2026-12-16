using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO.Compression;
using System.IO.Hashing;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Formats.Png;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PngBands {

    // --- [CHUNKS]

    private const int Frame = 3 * sizeof(uint);
    private const uint AdlerModulus = 65521;
    private static readonly uint s_header = BinaryPrimitives.ReadUInt32BigEndian("IHDR"u8);
    private static readonly uint s_data = BinaryPrimitives.ReadUInt32BigEndian("IDAT"u8);
    private static readonly uint s_end = BinaryPrimitives.ReadUInt32BigEndian("IEND"u8);
    private static readonly uint s_standard = BinaryPrimitives.ReadUInt32BigEndian("sRGB"u8);
    private static readonly uint s_primaries = BinaryPrimitives.ReadUInt32BigEndian("cHRM"u8);
    private static readonly uint s_gamma = BinaryPrimitives.ReadUInt32BigEndian("gAMA"u8);

    private static readonly PngImageFormatDetector s_detector = new();

    private static IEnumerable<(uint Name, long Data, uint Length)> Chunks(Stream stream)
        => LanguageExt.List.unfold((long)s_detector.HeaderSize, at => {
            Span<byte> header = stackalloc byte[2 * sizeof(uint)];
            stream.Position = at;
            int count = stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false);
            uint length = count == header.Length ? BinaryPrimitives.ReadUInt32BigEndian(header) : 0;
            return count == header.Length
                ? Some(((Name: BinaryPrimitives.ReadUInt32BigEndian(header[sizeof(uint)..]), Data: at + count, Length: length), at + Frame + length))
                : None;
        }).TakeWhile(static chunk => chunk.Name != s_end);

    // --- [COLOR]

    public static Option<ColorEncoding> Encoding(Stream stream) {
        Span<byte> signature = stackalloc byte[s_detector.HeaderSize];
        stream.Position = 0;
        int count = stream.ReadAtLeast(signature, signature.Length, throwOnEndOfStream: false);
        return s_detector.TryDetectFormat(signature[..count], out _)
            ? toSeq(Chunks(stream).TakeWhile(static chunk => chunk.Name != s_data)).Strict() switch {
                var chunks when chunks.Exists(static chunk => chunk.Name == s_standard) => Some(ColorEncoding.Srgb),
                var chunks => (
                    Stated(stream, chunks, s_primaries, 8).Bind(static at => Gamut.Of(new(at[2], at[3]), new(at[4], at[5]), new(at[6], at[7]), new WhitePoint(at[0], at[1])).ToOption()),
                    Stated(stream, chunks, s_gamma, 1).Bind(static stated => Decoding(stated[0]))) switch {
                        ( { IsNone: true }, { IsNone: true }) => None,
                        var (gamut, transfer) => Some(new ColorEncoding(gamut.IfNone(Gamut.StandardRgb), transfer.IfNone(Transfer.Gamma.Srgb))),
                    },
            }
            : None;
    }

    private static Option<Seq<double>> Stated(Stream stream, Seq<(uint Name, long Data, uint Length)> chunks, uint name, int count)
        => chunks.Find(chunk => chunk.Name == name && chunk.Length == count * sizeof(uint)).Bind(chunk => {
            byte[] data = new byte[chunk.Length];
            stream.Position = chunk.Data;
            return stream.ReadAtLeast(data, data.Length, throwOnEndOfStream: false) == data.Length
                ? Some(toSeq(Range(0, count)).Map(at => BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(at * sizeof(uint))) / 100_000d).Strict())
                : None;
        });

    private static Option<Transfer> Decoding(double gamma)
        => gamma switch {
            > 0.9999d and < 1.0001d => new Transfer.Linear(),
            > 0.4544d and < 0.4547d => Transfer.Gamma.Srgb,
            _ => Transfer.Gamma.Of((float)(1d / gamma)).ToOption().Map(static Transfer (power) => power),
        };

    // --- [WRITING]

    public static IO<Unit> Written(ReadOnlyMemory<byte> template, PixelFrame frame, OutputDepth depth, int channels, Stream stream) {
        (int width, int height, int bytes) = (frame.Extent.Width, frame.Extent.Height, channels * depth.SampleBytes);
        int line = checked(width * bytes);
        int rows = int.Clamp((1 << 20) / line, 1, height);
        int bands = (height + rows - 1) / rows;
        uint[] checksums = new uint[bands];
        Seq<(uint Name, ReadOnlyMemory<byte> Whole)> chunks = toSeq(Chunks(template.AsStream()))
            .Map(chunk => (chunk.Name, template.Slice((int)chunk.Data - 2 * sizeof(uint), (int)chunk.Length + Frame))).Strict();
        return
            from opened in ImageFile.Sent(stream, [
                .. template.Span[..s_detector.HeaderSize],
                .. chunks.AsEnumerable().TakeWhile(static chunk => chunk.Name != s_data)
                    .SelectMany(chunk => chunk.Name == s_header ? Chunk(s_header, [.. Words((uint)width, (uint)height), .. chunk.Whole.Span[16..21]]) : chunk.Whole.ToArray()),
                .. Chunk(s_data, [0x78, 0x9C]),
            ])
            from written in Kernels.Ordered(
                bands,
                use(static () => new MemoryStream()),
                (band, chunk) => checksums[band] = Chunked(chunk, coded => Deflated(frame, depth, bytes, band * rows, int.Min(rows, height - band * rows), coded)),
                async (_, coded, token) => {
                    await stream.WriteAsync(coded.GetBuffer().AsMemory(0, (int)coded.Length), token).ConfigureAwait(false);
                    return unit;
                })
            from closed in ImageFile.Sent(stream, [
                .. Chunk(s_data, [0x03, 0x00, .. Words(Range(0, bands).Fold(1u, (sum, band) => Joined(sum, checksums[band], (long)int.Min(rows, height - band * rows) * (line + 1))))]),
                .. chunks.AsEnumerable().SkipWhile(static chunk => chunk.Name != s_data).Where(static chunk => chunk.Name != s_data).SelectMany(static chunk => chunk.Whole.ToArray()),
                .. Chunk(s_end, []),
            ])
            select closed;
    }

    private static byte[] Words(params ReadOnlySpan<uint> values) {
        byte[] words = new byte[sizeof(uint) * values.Length];
        values.CopyTo(MemoryMarshal.Cast<byte, uint>(words.AsSpan()));
        Span<uint> reversed = MemoryMarshal.Cast<byte, uint>(BitConverter.IsLittleEndian ? words.AsSpan() : []);
        BinaryPrimitives.ReverseEndianness(reversed, reversed);
        return words;
    }

    private static byte[] Chunk(uint name, ReadOnlySpan<byte> data) {
        byte[] block = new byte[Frame + data.Length];
        BinaryPrimitives.WriteInt32BigEndian(block, data.Length);
        BinaryPrimitives.WriteUInt32BigEndian(block.AsSpan(sizeof(uint)), name);
        data.CopyTo(block.AsSpan(2 * sizeof(uint)));
        BinaryPrimitives.WriteUInt32BigEndian(block.AsSpan(2 * sizeof(uint) + data.Length), Crc32.HashToUInt32(block.AsSpan(sizeof(uint), sizeof(uint) + data.Length)));
        return block;
    }

    private static uint Joined(uint left, uint right, long length) {
        (ulong span, uint first, uint second) = ((ulong)(length % AdlerModulus), left & ushort.MaxValue, right & ushort.MaxValue);
        uint low = (first + second + AdlerModulus - 1) % AdlerModulus;
        return (uint)((((left >> 16) + (right >> 16) + span * (first + AdlerModulus - 1)) % AdlerModulus) << 16) | low;
    }

    private static uint Chunked(MemoryStream chunk, Func<Stream, (uint Checksum, long Length)> deflated) {
        chunk.SetLength(0);
        Span<byte> scratch = stackalloc byte[2 * sizeof(uint)];
        BinaryPrimitives.WriteInt32BigEndian(scratch, 0);
        BinaryPrimitives.WriteUInt32BigEndian(scratch[sizeof(uint)..], s_data);
        chunk.Write(scratch);
        (uint checksum, long length) = deflated(chunk);
        chunk.SetLength(length);
        Span<byte> whole = chunk.GetBuffer().AsSpan(0, (int)length);
        BinaryPrimitives.WriteInt32BigEndian(whole, whole.Length - 2 * sizeof(uint));
        BinaryPrimitives.WriteUInt32BigEndian(scratch, Crc32.HashToUInt32(whole[sizeof(uint)..]));
        chunk.Write(scratch[..sizeof(uint)]);
        return checksum;
    }

    private static (uint Checksum, long Length) Deflated(PixelFrame frame, OutputDepth depth, int pixel, int top, int rows, Stream coded) {
        int line = frame.Extent.Width * pixel;
        Adler32 checksum = new();
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(line / depth.SampleBytes);
        using MemoryOwner<byte> raw = MemoryOwner<byte>.Allocate(2 * line);
        using MemoryOwner<byte> filtered = MemoryOwner<byte>.Allocate(2 * (line + 1));
        using MemoryOwner<int> magnitudes = MemoryOwner<int>.Allocate(line);
        using DeflateStream deflate = new(coded, CompressionLevel.Optimal, leaveOpen: true);
        Span<byte> previous = raw.Span.Slice(line * (top & 1 ^ 1), line);
        if (top is 0) previous.Clear();
        else Stored(top - 1, previous);
        Range(top, rows).Iter(y => {
            Span<byte> above = raw.Span.Slice(line * (y & 1 ^ 1), line);
            Span<byte> row = raw.Span.Slice(line * (y & 1), line);
            Stored(y, row);
            Span<byte> left = filtered.Span[..(line + 1)];
            Span<byte> up = filtered.Span[(line + 1)..];
            (left[0], up[0]) = (1, 2);
            row[..pixel].CopyTo(left[1..]);
            TensorPrimitives.Subtract(row[pixel..], row[..^pixel], left[(1 + pixel)..]);
            TensorPrimitives.Subtract(row, above, up[1..]);
            ReadOnlySpan<byte> least = Weight(left[1..]) <= Weight(up[1..]) ? left : up;
            checksum.Append(least);
            deflate.Write(least);
        });
        deflate.Flush();
        return (checksum.GetCurrentHashAsUInt32(), coded.Length);

        void Stored(int y, Span<byte> row) {
            frame.Samples(y, samples.Span);
            depth.Encode(samples.Span, row);
            depth.ToBigEndian(row);
        }

        int Weight(ReadOnlySpan<byte> differences) {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, sbyte>(differences), magnitudes.Span);
            return TensorPrimitives.SumOfMagnitudes(magnitudes.Span);
        }
    }
}
