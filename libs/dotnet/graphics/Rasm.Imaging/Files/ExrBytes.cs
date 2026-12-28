using System.Buffers.Binary;
using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using Egami;
using Egami.Formats.Exr;
using Egami.Pixels;
using Microsoft.Win32.SafeHandles;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The bytes of an EXR file behind a chunk table that leads only to chunks the file holds. Readers on any thread share them")]
internal sealed class ExrBytes : IExactDataSource, IAsyncExactDataSource {
    private const int ExactFloats = 1 << 24;
    private static readonly ReaderOptions s_options = new(new ReaderLimits(maximumReadRequestByteCount: System.Array.MaxLength,
        maximumCompressedBlockByteCount: System.Array.MaxLength, maximumUncompressedBlockByteCount: System.Array.MaxLength, maximumMaterializedByteCount: long.MaxValue));

    [Description("Reads headers alone. It hands over an empty chunk table, as one entry that leads nowhere fails a whole file, and notes where the table ends")]
    private sealed class Survey(ExrBytes bytes) : IExactDataSource {
        internal ExrReader Reader => field ??= ExrReader.OpenSource(this, s_options);
        internal long End { get; private set; }

        public bool HasKnownLength => false;
        public long Length => bytes.Length;
        public bool TryGetLength(out long length) => bytes.TryGetLength(out length);

        public DataTransferResult ReadExactly(long offset, Span<byte> destination) {
            End = offset + destination.Length;
            if (Reader.State is not ReaderState.ReadingOffsetTables) return bytes.ReadExactly(offset, destination);
            destination.Clear();
            return DataTransferResult.Success(destination.Length);
        }
    }

    private readonly ImageBytes _bytes;
    private ReadOnlyMemory<byte> _start;

    private ExrBytes(ImageBytes bytes) {
        _bytes = bytes;
        byte[] start = new byte[1 << 16];
        _start = start.AsMemory(0, Fill(0L, start));
    }

    internal static Fin<ExrBytes> Opened(ImageBytes bytes) {
        ExrBytes held = new(bytes);
        Survey survey = new(held);
        using ExrReader reader = survey.Reader;
        return Succeeded(reader.ParseHeader()).Map(_ => {
            held._start = held.Mended(reader, survey.End);
            return held;
        });
    }

    internal IO<ExrReader> Reader()
        => (from reader in use(() => ExrReader.OpenSource(this, s_options))
            from parsed in IO.lift(Succeeded(reader.ParseHeader()))
            select reader).BracketFail();

    // --- [READING]

    public bool HasKnownLength => false;
    public long Length => _bytes switch { FileStream file => RandomAccess.GetLength(file.SafeFileHandle), ReadOnlyMemory<byte> data => data.Length };

    [Description("Unstated, as a file still being written outgrows it")]
    public bool TryGetLength(out long length) {
        length = 0L;
        return false;
    }

    public DataTransferResult ReadExactly(long offset, Span<byte> destination) {
        if (offset + destination.Length <= _start.Length) {
            _start.Span.Slice((int)offset, destination.Length).CopyTo(destination);
            return DataTransferResult.Success(destination.Length);
        }

        int count = Fill(offset, destination);
        return count == destination.Length ? DataTransferResult.Success(count) : DataTransferResult.EndOfSource(count);
    }

    public ValueTask<DataTransferResult> ReadExactlyAsync(long offset, Memory<byte> destination, CancellationToken cancellationToken = default) {
        cancellationToken.ThrowIfCancellationRequested();
        return new(ReadExactly(offset, destination.Span));
    }

    private int Fill(long offset, Span<byte> destination) {
        return _bytes switch {
            ReadOnlyMemory<byte> data => Copied(data.Span[(int)long.Min(offset, data.Length)..], destination),
            FileStream file => Read(file.SafeFileHandle, offset, destination),
        };

        static int Copied(ReadOnlySpan<byte> held, Span<byte> destination) {
            int count = int.Min(held.Length, destination.Length);
            held[..count].CopyTo(destination);
            return count;
        }

        static int Read(SafeFileHandle file, long offset, Span<byte> destination) {
            int count = 0;
            while (count < destination.Length && RandomAccess.Read(file, destination[count..], offset + count) is > 0 and var read)
                count += read;
            return count;
        }
    }

    // --- [RECOVERY]

    private byte[] Mended(ExrReader reader, long end) {
        byte[] start = new byte[end];
        _ = Fill(0L, start);
        Span<long> table = MemoryMarshal.Cast<byte, long>(start.AsSpan(^(sizeof(long) * Enumerable.Range(0, reader.NumParts).Sum(reader.GetNumBlocks))..));
        long length = Length;
        foreach (ref long offset in table)
            offset = offset >= end && offset < length ? offset : 0L;
        if (table.Contains(0L)) Walk(reader, start, table, length);
        return start;
    }

    [Description("Steps from chunk to chunk to fill what a table leaves out, which is all of it until a writer is done")]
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
            _ = Fill(at, MemoryMarshal.AsBytes(words));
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

    [Description("The samples of one block in the order a chunk stores them. Of a DWA block it fills the wanted channels alone")]
    internal Fin<Unit> Decode(ExrReader reader, BlockInfo block, Func<Channel, bool> wanted, Memory<byte> samples)
        => (block.IsMissing, reader.GetHeader(block.PartIndex)) switch {
            (true, _) => Fault.Of(ImagingReason.Missing, block.Region),
            (_, { Compression: TinyEXR.Compression.DWAA or TinyEXR.Compression.DWAB } header) => Single(header, block).Bind(file => Try.lift(() => Unpacked(header, block, file, wanted, samples.Span)).Run()),
            _ => Try.lift(() => reader.DecodeBlock(block.PartIndex, block.BlockIndex, samples.Span)).Run().Bind(Succeeded),
        };

    [Description("One block as a file of its own, for a decoder that takes files alone")]
    private Fin<MemoryStream> Single(Header header, BlockInfo block) {
        byte[] lead = new byte[block.ChunkHeaderByteCount];
        _ = Fill(block.FileOffset, lead);
        int size = BinaryPrimitives.ReadInt32LittleEndian(lead.AsSpan(^sizeof(int)..));
        int[] place = block.IsTiled ? [block.TileX, block.TileY, block.LevelX, block.LevelY] : [block.Region.MinY];
        return from placed in Fault.Unless(size > 0 && (ulong)size <= block.UncompressedByteCount
                   && MemoryMarshal.Cast<byte, int>(lead)[..^1].EndsWith(place), ImagingReason.Malformed, block.Region)
               let packed = new byte[size]
               from filled in Fault.Unless(Fill(block.FileOffset + lead.Length, packed) == size, ImagingReason.Malformed, block.Region)
               select Written(packed);

        MemoryStream Written(byte[] packed) {
            const int Magic = 20_000_630;
            const int Version = 2;
            const int Tiled = 1 << 9;
            const int LongNames = 1 << 10;
            Box2i region = block.Region;
            int[] corner = block.IsTiled ? [0, 0, 0, 0] : [region.MinY];
            MemoryStream file = new();
            using BinaryWriter writer = new(file, Encoding.UTF8, leaveOpen: true);
            writer.Write(Magic);
            writer.Write(Version | LongNames | (block.IsTiled ? Tiled : 0));
            Attribute("channels", "chlist", [.. header.Channels.SelectMany(static channel => (byte[])[
                .. Encoding.UTF8.GetBytes(channel.Name), 0, .. MemoryMarshal.AsBytes([(int)channel.PixelType, channel.PerceptuallyLinear ? 1 : 0, channel.XSampling, channel.YSampling])]), 0]);
            Attribute("compression", "compression", [(byte)header.Compression]);
            foreach (string window in (string[])["dataWindow", "displayWindow"])
                Attribute(window, "box2i", MemoryMarshal.AsBytes([region.MinX, region.MinY, region.MaxX, region.MaxY]));
            if (block.IsTiled) Attribute("tiles", "tiledesc", [.. MemoryMarshal.AsBytes([(int)region.Width, (int)region.Height]), 0]);
            writer.Write((byte)0);
            writer.Write(file.Position + sizeof(long));
            writer.Write(MemoryMarshal.AsBytes(corner.AsSpan()));
            writer.Write(packed.Length);
            writer.Write(packed);
            return file;

            void Attribute(string name, string type, ReadOnlySpan<byte> value) {
                writer.Write(Encoding.UTF8.GetBytes($"{name}\0{type}\0"));
                writer.Write(value.Length);
                writer.Write(value);
            }
        }
    }

    private static Unit Unpacked(Header header, BlockInfo block, MemoryStream file, Func<Channel, bool> wanted, Span<byte> samples) {
        Raster<GrayF32>?[] planes = [.. header.Channels.Select(channel => {
            file.Position = 0L;
            return wanted(channel) ? ExrImage.ReadChannel(file, channel.Name, new ExrReaderOptions { Recovery = Egami.Formats.RecoveryMode.Strict }) : null;
        })];
        try {
            for (int y = block.Region.MinY; y <= block.Region.MaxY; y++) {
                for (int index = 0; index < planes.Length; index++) {
                    Channel channel = header.Channels[index];
                    if (y % channel.YSampling is not 0) continue;
                    Span<byte> row = samples[..((int)block.Region.Width / channel.XSampling * (channel.PixelType is PixelType.Half ? 2 : 4))];
                    samples = samples[row.Length..];
                    if (planes[index] is { } plane) Stored(channel.PixelType, MemoryMarshal.Cast<GrayF32, float>(plane.Row((y - block.Region.MinY) / channel.YSampling)), row);
                }
            }
        } finally {
            foreach (Raster<GrayF32>? plane in planes)
                plane?.Dispose();
        }

        return unit;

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
                    break;
                default:
                    values.CopyTo(MemoryMarshal.Cast<byte, float>(row));
                    return;
            }
        }
    }

    internal static Fin<Unit> Succeeded(ReaderResult result)
        => Fault.Unless(result.IsSuccess, ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));
}
