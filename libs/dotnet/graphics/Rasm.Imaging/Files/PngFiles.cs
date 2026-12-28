using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO.Compression;
using System.IO.Hashing;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.PixelFormats;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PngFiles {
    private const int Frame = 3 * sizeof(uint);
    private const uint AdlerModulus = 65521;
    private static readonly uint s_header = BinaryPrimitives.ReadUInt32BigEndian("IHDR"u8);
    private static readonly uint s_data = BinaryPrimitives.ReadUInt32BigEndian("IDAT"u8);
    private static readonly uint s_end = BinaryPrimitives.ReadUInt32BigEndian("IEND"u8);
    private static readonly uint s_standard = BinaryPrimitives.ReadUInt32BigEndian("sRGB"u8);
    private static readonly uint s_primaries = BinaryPrimitives.ReadUInt32BigEndian("cHRM"u8);
    private static readonly uint s_gamma = BinaryPrimitives.ReadUInt32BigEndian("gAMA"u8);

    private static readonly PngImageFormatDetector s_detector = new();
    private static readonly UTF8Encoding s_strictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [READING]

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

    public static Option<ColorEncoding> Encoding(Stream stream) {
        Seq<(uint Name, long Data, uint Length)> chunks = toSeq(Chunks(stream).TakeWhile(static chunk => chunk.Name != s_data)).Strict();
        if (chunks.Exists(static chunk => chunk.Name == s_standard && chunk.Length is 1)) return Some(ColorEncoding.Srgb);

        Option<Gamut> gamut = Stated(stream, chunks, s_primaries, 8)
            .Bind(static at => Gamut.Of(new(at[2], at[3]), new(at[4], at[5]), new(at[6], at[7]), new WhitePoint(at[0], at[1])).ToOption());
        Option<Transfer> transfer = Stated(stream, chunks, s_gamma, 1).Bind(static stated => Decoding(stated[0]));
        return gamut.IsNone && transfer.IsNone ? None : Some(new ColorEncoding(gamut.IfNone(Gamut.StandardRgb), transfer.IfNone(Transfer.Gamma.Srgb)));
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

    internal static IO<Unit> Written(ImageFile.Png file, FileMetadata metadata, Stream stream)
        => (from tagged in IO.lift(file.Pixels.Content.Encoding.Traverse(encoding => (Icc: encoding.Icc(metadata.Created), encoding.Cicp) switch {
            { Icc.IsNone: true, Cicp.IsNone: true } => RasterFiles.Untagged(encoding),
            var forms => Fin.Succ(forms),
        }).As())
            from valid in IO.lift(Fielded(metadata.Fields))
            from image in use(static () => new SixLabors.ImageSharp.Image<Rgba64>(1, 1))
            from header in use(static () => new MemoryStream())
            from described in IO.lift(() => {
                RasterFiles.Describe(image.Metadata, file.Pixels.Content, metadata, tagged.Bind(static forms => forms.Icc));
                tagged.Bind(static forms => forms.Cicp).Iter(cicp => image.Metadata.CicpProfile = cicp);
                image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq()
                    .Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
            })
            let encoder = new PngEncoder { BitDepth = (PngBitDepth)file.Depth.Bits, ColorType = file.Alpha ? PngColorType.RgbWithAlpha : PngColorType.Rgb }
            from encoded in IO.liftAsync(environment => image.SaveAsync(header, encoder, environment.Token).ToUnit())
            from written in Written(header.GetBuffer().AsMemory(0, (int)header.Length), file, stream)
            select written).Bracket();

    private static Fin<Unit> Fielded(Map<string, string> fields)
        => fields.ToSeq().Find(static field => field.Key.Length is < 1 or > 79
                || field.Key[0] is ' ' || field.Key[^1] is ' ' || field.Key.Contains("  ", StringComparison.Ordinal)
                || field.Key.AsSpan().ContainsAnyExceptInRange(' ', '\u00ff') || field.Key.AsSpan().ContainsAnyInRange('\u007f', '\u00a0')
                || field.Value.AsSpan().Contains('\0') || (field.Value.AsSpan().ContainsAnyInRange('\ud800', '\udfff')
                    && Try.lift(() => s_strictUtf8.GetByteCount(field.Value)).Run().IsFail))
            .Match<Fin<Unit>>(Some: static field => Fault.Of(ImagingReason.Malformed, field.Key), None: static () => unit);

    private static IO<Unit> Written(ReadOnlyMemory<byte> template, ImageFile.Png file, Stream stream) {
        (int width, int height, int bytes) = (file.Pixels.Extent.Width, file.Pixels.Extent.Height, (file.Alpha ? 4 : 3) * file.Depth.SampleBytes);
        int line = checked(width * bytes);
        int rows = int.Clamp((1 << 20) / line, 1, height);
        uint[] checksums = new uint[(int)(((long)height + rows - 1) / rows)];
        Seq<(uint Name, ReadOnlyMemory<byte> Whole)> chunks = toSeq(Chunks(template.AsStream()))
            .Map(chunk => (chunk.Name, template.Slice((int)chunk.Data - 2 * sizeof(uint), (int)chunk.Length + Frame))).Strict();
        return
            from opened in ImageFile.Sent(stream, [
                .. template.Span[..s_detector.HeaderSize],
                .. chunks.AsEnumerable().TakeWhile(static chunk => chunk.Name != s_data)
                    .SelectMany(chunk => chunk.Name == s_header ? Chunk(s_header, [.. ColorEncoding.BigEndian([(uint)width, (uint)height]), .. chunk.Whole.Span[16..21]]) : chunk.Whole.ToArray()),
                .. Chunk(s_data, [0x78, 0x9C]),
            ])
            from written in PixelStream.Strips(Seq(file.Pixels), rows,
                (_, strip, frame, chunk) => checksums[strip] = Deflated(frame, file.Depth, bytes, strip * rows, int.Min(rows, height - strip * rows), chunk),
                async (_, _, coded, token) => {
                    await stream.WriteAsync(coded.WrittenMemory[..(Frame + BinaryPrimitives.ReadInt32BigEndian(coded.WrittenSpan))], token).ConfigureAwait(false);
                    return unit;
                }, above: 1)
            from closed in ImageFile.Sent(stream, [
                .. Chunk(s_data, [0x03, 0x00, .. ColorEncoding.BigEndian([
                    Range(0, checksums.Length).Fold(1u, (sum, strip) => Joined(sum, checksums[strip], (long)int.Min(rows, height - strip * rows) * (line + 1))),
                ])]),
                .. chunks.AsEnumerable().SkipWhile(static chunk => chunk.Name != s_data).Where(static chunk => chunk.Name != s_data).SelectMany(static chunk => chunk.Whole.ToArray()),
                .. Chunk(s_end, []),
            ])
            select closed;
    }

    private static byte[] Chunk(uint name, ReadOnlySpan<byte> data) {
        byte[] block = new byte[Frame + data.Length];
        data.CopyTo(block.AsSpan(2 * sizeof(uint)));
        Framed(block, name);
        return block;
    }

    private static void Framed(Span<byte> chunk, uint name) {
        BinaryPrimitives.WriteInt32BigEndian(chunk, chunk.Length - Frame);
        BinaryPrimitives.WriteUInt32BigEndian(chunk[sizeof(uint)..], name);
        BinaryPrimitives.WriteUInt32BigEndian(chunk[^sizeof(uint)..], Crc32.HashToUInt32(chunk[sizeof(uint)..^sizeof(uint)]));
    }

    private static uint Joined(uint left, uint right, long length) {
        (ulong span, uint first, uint second) = ((ulong)(length % AdlerModulus), left & ushort.MaxValue, right & ushort.MaxValue);
        uint low = (first + second + AdlerModulus - 1) % AdlerModulus;
        return (uint)((((left >> 16) + (right >> 16) + span * (first + AdlerModulus - 1)) % AdlerModulus) << 16) | low;
    }

    private static uint Deflated(PixelFrame frame, OutputDepth depth, int pixel, int top, int rows, ArrayPoolBufferWriter<byte> chunk) {
        int line = frame.Extent.Width * pixel;
        Adler32 checksum = new();
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(line / depth.SampleBytes);
        using MemoryOwner<byte> raw = MemoryOwner<byte>.Allocate(2 * line);
        using MemoryOwner<byte> filtered = MemoryOwner<byte>.Allocate(2 * (line + 1));
        using MemoryOwner<float> magnitudes = MemoryOwner<float>.Allocate(line);
        Span<byte> previous = raw.Span.Slice(line * (top & 1 ^ 1), line);
        if (top is 0) previous.Clear();
        else Stored(top - 1, previous);
        Reserve(2 * sizeof(uint));
        int end;
        using (Stream coded = chunk.AsStream())
        using (DeflateStream deflate = new(coded, CompressionLevel.Optimal, leaveOpen: true)) {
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
            end = chunk.WrittenCount;
        }

        Reserve(sizeof(uint));
        Framed(chunk.DangerousGetArray().AsSpan(0, end + sizeof(uint)), s_data);
        return checksum.GetCurrentHashAsUInt32();

        void Reserve(int count) {
            _ = chunk.GetSpan(count);
            chunk.Advance(count);
        }

        void Stored(int y, Span<byte> row) {
            frame.Samples(y, samples.Span);
            depth.Encode(samples.Span, row);
            depth.ToBigEndian(row);
        }

        float Weight(ReadOnlySpan<byte> differences) {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, sbyte>(differences), magnitudes.Span);
            return TensorPrimitives.SumOfMagnitudes(magnitudes.Span);
        }
    }
}
