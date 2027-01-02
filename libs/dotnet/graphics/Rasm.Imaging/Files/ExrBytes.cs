using System.Buffers.Binary;
using System.Collections.Generic;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Egami;
using Egami.Formats.Exr;
using Egami.Pixels;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ExrBytes : IExactDataSource, IAsyncExactDataSource {
    private const int ExactFloats = 1 << 24;

    private static readonly ReaderOptions s_options = new(new ReaderLimits(maximumReadRequestByteCount: System.Array.MaxLength,
        maximumCompressedBlockByteCount: System.Array.MaxLength, maximumUncompressedBlockByteCount: System.Array.MaxLength, maximumMaterializedByteCount: long.MaxValue));

    private readonly ImageBytes _bytes;
    private ReadOnlyMemory<byte> _start;
    private ExrReader? _survey;
    private long _end;

    private ExrBytes(ImageBytes bytes) {
        _bytes = bytes;
        byte[] start = new byte[1 << 16];
        _start = start.AsMemory(0, _bytes.Fill(0L, start));
    }

    public bool HasKnownLength => false;
    public long Length => _bytes.Length;

    internal static Fin<ExrBytes> Opened(ImageBytes bytes) {
        ExrBytes held = new(bytes);
        using ExrReader reader = ExrReader.OpenSource(held, s_options);
        held._survey = reader;
        return Succeeded(reader.ParseHeader()).Map(_ => {
            held._survey = null;
            held._start = held.Mended(reader);
            return held;
        });
    }

    internal IO<ExrReader> Reader()
        => (from reader in use(() => ExrReader.OpenSource(this, s_options))
            from parsed in IO.lift(Succeeded(reader.ParseHeader()))
            select reader).BracketFail();

    // --- [READING]

    public bool TryGetLength(out long length) {
        length = 0L;
        return false;
    }

    public DataTransferResult ReadExactly(long offset, Span<byte> destination) {
        if (_survey?.State is ReaderState.ReadingOffsetTables) {
            _end = offset + destination.Length;
            destination.Clear();
            return DataTransferResult.Success(destination.Length);
        }

        if (offset + destination.Length <= _start.Length) {
            _start.Span.Slice((int)offset, destination.Length).CopyTo(destination);
            return DataTransferResult.Success(destination.Length);
        }

        int count = _bytes.Fill(offset, destination);
        return count == destination.Length ? DataTransferResult.Success(count) : DataTransferResult.EndOfSource(count);
    }

    public ValueTask<DataTransferResult> ReadExactlyAsync(long offset, Memory<byte> destination, CancellationToken cancellationToken = default) {
        cancellationToken.ThrowIfCancellationRequested();
        return new(ReadExactly(offset, destination.Span));
    }

    // --- [RECOVERY]

    private byte[] Mended(ExrReader reader) {
        byte[] start = new byte[_end];
        _ = _bytes.Fill(0L, start);
        Span<long> table = MemoryMarshal.Cast<byte, long>(start.AsSpan(^(sizeof(long) * Enumerable.Range(0, reader.NumParts).Sum(reader.GetNumBlocks))..));
        long length = Length;
        foreach (ref long offset in table)
            offset = offset >= _end && offset < length ? offset : 0L;
        if (table.Contains(0L)) Walk(reader, start, table, length);
        return start;
    }

    private void Walk(ExrReader reader, ReadOnlySpan<byte> start, Span<long> table, long length) {
        const int Multipart = 1 << 12;
        Dictionary<(int Part, int Column, int Row, int LevelX, int LevelY), int> places = [];
        for (int part = 0; part < reader.NumParts; part++) {
            for (int block = 0; block < reader.GetNumBlocks(part); block++) {
                BlockInfo info = reader.GetBlockInfo(part, block);
                places.Add(info.IsTiled ? (part, info.TileX, info.TileY, info.LevelX, info.LevelY) : (part, 0, info.Region.MinY, 0, 0), places.Count);
            }
        }

        int lead = (BinaryPrimitives.ReadInt32LittleEndian(start[sizeof(int)..]) & Multipart) is 0 ? 0 : 1;
        Span<int> words = stackalloc int[11];
        for (long at = start.Length, next; at < length; at = next) {
            words.Clear();
            _ = _bytes.Fill(at, MemoryMarshal.AsBytes(words));
            int part = lead is 0 ? 0 : words[0];
            if (part < 0 || part >= reader.NumParts) break;

            Header header = reader.GetHeader(part);
            ReadOnlySpan<int> place = words[lead..];
            int coordinates = header.IsTiled ? 4 : 1;
            ReadOnlySpan<byte> sizes = MemoryMarshal.AsBytes(place[coordinates..]);
            long size = header.IsDeep ? BinaryPrimitives.ReadInt64LittleEndian(sizes) + BinaryPrimitives.ReadInt64LittleEndian(sizes[sizeof(long)..]) : place[coordinates];
            next = at + sizeof(int) * (lead + coordinates + (header.IsDeep ? 6 : 1)) + size;
            if (size <= 0L || next > length
                || !places.TryGetValue(header.IsTiled ? (part, place[0], place[1], place[2], place[3]) : (part, 0, place[0], 0, 0), out int index)) break;
            if (table[index] is 0L) table[index] = at;
        }
    }

    // --- [DECODING]

    internal Fin<Unit> Decode(ExrReader reader, Header header, BlockInfo block, Func<Option<Channel>, bool> wanted, Memory<byte> samples)
        => (block.IsMissing, header.Compression) switch {
            (true, _) => Fault.Of(ImagingReason.Missing, block.Region),
            (_, TinyEXR.Compression.DWAA or TinyEXR.Compression.DWAB) => Unpacked(header, block, wanted, samples),
            _ => Try.lift(() => reader.DecodeBlock(block.PartIndex, block.BlockIndex, samples.Span)).Run().Bind(Succeeded),
        };

    private Fin<Unit> Unpacked(Header header, BlockInfo block, Func<Option<Channel>, bool> wanted, Memory<byte> samples) {
        const int Tiled = 1 << 9;
        const int LongNames = 1 << 10;
        Box2i region = block.Region;
        Span<byte> lead = stackalloc byte[block.ChunkHeaderByteCount];
        int length = _bytes.Fill(block.FileOffset, lead);
        ReadOnlySpan<int> words = MemoryMarshal.Cast<byte, int>(lead);
        ReadOnlySpan<int> place = block.IsTiled ? [block.TileX, block.TileY, block.LevelX, block.LevelY] : [region.MinY];
        int size = length == lead.Length ? words[^1] : -1;
        if (size < 0 || block.UncompressedByteCount is not { } limit || (ulong)size > limit || (size is 0 && limit > 0)
            || !words[..^1].EndsWith(place) || (words.Length > place.Length + 1 && words[0] != block.PartIndex))
            return Fault.Of(ImagingReason.Malformed, region);

        if ((ulong)size == limit) return Fault.Unless(_bytes.Fill(block.FileOffset + length, samples.Span[..size]) == size, ImagingReason.Malformed, region);

        using MemoryStream file = new();
        using BinaryWriter writer = new(file, Encoding.UTF8, leaveOpen: true);
        writer.Write(_start.Span[..sizeof(int)]);
        writer.Write(_start.Span[sizeof(int)] | LongNames | (block.IsTiled ? Tiled : 0));
        Attribute("channels", "chlist", [.. header.Channels.SelectMany(static channel => (byte[])[
            .. Encoding.UTF8.GetBytes(channel.Name), 0, .. MemoryMarshal.AsBytes([(int)channel.PixelType, channel.PerceptuallyLinear ? 1 : 0, channel.XSampling, channel.YSampling])]), 0]);
        Attribute("compression", "compression", [(byte)header.Compression]);
        foreach (string window in (string[])["dataWindow", "displayWindow"])
            Attribute(window, "box2i", MemoryMarshal.AsBytes([region.MinX, region.MinY, region.MaxX, region.MaxY]));
        if (block.IsTiled) Attribute("tiles", "tiledesc", [.. MemoryMarshal.AsBytes([(int)region.Width, (int)region.Height]), 0]);
        writer.Write((byte)0);
        writer.Write(file.Position + sizeof(long));
        ReadOnlySpan<int> corner = block.IsTiled ? [0, 0, 0, 0] : [region.MinY];
        writer.Write(MemoryMarshal.AsBytes(corner));
        writer.Write(size);
        file.SetLength(file.Position + size);
        return Fault.Unless(_bytes.Fill(block.FileOffset + length, file.GetBuffer().AsSpan((int)file.Position, size)) == size, ImagingReason.Malformed, region)
            .Bind(_ => Try.lift(Decoded).Run());

        void Attribute(string name, string type, ReadOnlySpan<byte> value) {
            writer.Write(Encoding.UTF8.GetBytes($"{name}\0{type}\0"));
            writer.Write(value.Length);
            writer.Write(value);
        }

        Unit Decoded() {
            using SpanOwner<int> rows = SpanOwner<int>.Allocate((int)region.Height);
            int offset = 0;
            for (int line = 0; line < rows.Length; line++) {
                rows.Span[line] = offset;
                foreach (Channel channel in header.Channels)
                    if ((region.MinY + line) % channel.YSampling is 0) offset += channel.RowBytes(region.Width);
            }

            ExrReaderOptions options = new() { Recovery = Egami.Formats.RecoveryMode.Strict };
            IGrouping<Option<string>, Channel>? rgb = header.Channels.GroupBy(static channel => ExrPlane.Prefix(channel.Name))
                .FirstOrDefault(group => !group.Any(static channel => string.Equals(ExrPlane.LocalName(channel.Name), ExrChannels.Rgba.Names[^1], StringComparison.Ordinal))
                    && ExrChannels.Rgb.Names.ForAll(name => group.Any(channel => channel is { XSampling: 1, YSampling: 1, PixelType: PixelType.Half or PixelType.Float }
                        && string.Equals(ExrPlane.LocalName(channel.Name), name, StringComparison.Ordinal) && wanted(channel))));
            file.Position = 0;
            using Raster<RgbaF32>? colors = rgb is null ? null : Raster.Load<RgbaF32>(file, options: options with { Layer = rgb.Key.ValueUnsafe() });
            using SpanOwner<float> samplesOfColor = SpanOwner<float>.Allocate(colors?.Width ?? 0);
            foreach (Channel channel in header.Channels) {
                file.Position = 0;
                int bytes = channel.RowBytes(region.Width);
                int first = (int)((channel.YSampling - (long)region.MinY % channel.YSampling) % channel.YSampling);
                int component = rgb?.Contains(channel) is true ? ExrChannels.Rgb.Names.AsSpan().IndexOf(ExrPlane.LocalName(channel.Name)) : -1;
                using Raster<GrayF32>? plane = component < 0 && wanted(channel) && first < rows.Length ? ExrImage.ReadChannel(file, channel.Name, options) : null;
                for (int line = first; line < rows.Length; line += channel.YSampling) {
                    Span<byte> row = samples.Span.Slice(rows.Span[line], bytes);
                    if (component >= 0 && colors is not null) {
                        MemoryMarshal.Cast<RgbaF32, float>(colors.Row(line)).AsSpan2D(colors.Width, 4).GetColumn(component).CopyTo(samplesOfColor.Span);
                        Stored(channel.PixelType, samplesOfColor.Span, row);
                    } else if (plane is not null) Stored(channel.PixelType, MemoryMarshal.Cast<GrayF32, float>(plane.Row(line / channel.YSampling)), row);
                    rows.Span[line] += bytes;
                }
            }

            return unit;
        }

        static void Stored(PixelType type, ReadOnlySpan<float> values, Span<byte> row) {
            switch (type) {
                case PixelType.Half:
                    TensorPrimitives.ConvertTruncating(values, MemoryMarshal.Cast<byte, Half>(row));
                    return;
                case PixelType.UInt when TensorPrimitives.Max(values) >= ExactFloats:
                    throw Fault.Of(ImagingReason.Unsupported, type).ToErrorException();
                case PixelType.UInt:
                    TensorPrimitives.ConvertSaturating(values, MemoryMarshal.Cast<byte, uint>(row));
                    return;
                case PixelType.Float:
                    values.CopyTo(MemoryMarshal.Cast<byte, float>(row));
                    return;
                default:
                    throw Fault.Of(ImagingReason.Unsupported, type).ToErrorException();
            }
        }
    }

    internal static Fin<Unit> Succeeded(ReaderResult result)
        => Fault.Unless(result.IsSuccess, ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));
}
