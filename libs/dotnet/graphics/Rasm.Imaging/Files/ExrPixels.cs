using System.Buffers.Binary;
using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Pixels;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class PositionedSource(SafeFileHandle file) : IExactDataSource {
    public long Length { get; } = RandomAccess.GetLength(file);

    public bool HasKnownLength => true;

    public bool TryGetLength(out long length) {
        length = Length;
        return true;
    }

    public DataTransferResult ReadExactly(long offset, Span<byte> destination) {
        int transferred = 0;
        try {
            while (transferred < destination.Length) {
                int count = RandomAccess.Read(file, destination[transferred..], checked(offset + transferred));
                if (count is 0) return DataTransferResult.EndOfSource(transferred);

                transferred += count;
            }

            return DataTransferResult.Success(transferred);
        } catch (ObjectDisposedException error) {
            return DataTransferResult.Disposed(transferred, error);
        } catch (IOException error) {
            return DataTransferResult.IoError(transferred, error);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrPixels {
    private sealed class Target(int order, ExrLayout layout, Point origin, PixelExtent size, PixelExtent extent, PixelContent content) {
        private readonly Vector4[] _pixels = GC.AllocateUninitializedArray<Vector4>(size.Width * size.Height);
        private readonly Memory2D<uint> _exact = layout.ExactUInt32 is not null
            ? new(new uint[size.Width * size.Height], size.Height, size.Width) : default;

        internal int Order => order;
        internal bool Subsampled => layout.Subsampled;
        internal PixelFrame Frame => new(origin, size, extent, content, _pixels, _exact.IsEmpty ? None : Some((ReadOnlyMemory2D<uint>)_exact));

        internal Unit Paint(Header header, PartLevel level) => Painted(level, header, layout, new Memory2D<Vector4>(_pixels, size.Height, size.Width), _exact);
    }

    internal static IO<Seq<(int Order, PixelFrame Frame)>> Read(
        ExrReader reader, SafeFileHandle file, int part, Header header, Seq<(int Order, ExrLayout Layout)> views)
        => from extent in IO.lift(ExrHeader.Extent(header.DisplayWindow))
           from size in IO.lift(ExrHeader.Extent(header.DataWindow))
           let origin = new Point(int.CreateChecked((long)header.DataWindow.MinX - header.DisplayWindow.MinX),
               int.CreateChecked((long)header.DataWindow.MinY - header.DisplayWindow.MinY))
           let destinations = views.Map(view => new Target(view.Order, view.Layout, origin, size, extent, ExrHeader.Content(header, view.Layout.Alpha))).Strict()
           from painted in Paint(reader, file, part, header, destinations)
           select destinations.Map(static target => (target.Order, target.Frame)).Strict();

    private static IO<Unit> Paint(ExrReader reader, SafeFileHandle file, int part, Header header, Seq<Target> destinations) {
        return destinations.Exists(static target => target.Subsampled)
            ? IO.liftVAsync(environment => reader.ReadPartAsync(part, environment.Token)).Bind(result => IO.lift(Into(result)))
            : Kernels.Banded(Reads(reader, part, header), use(IO.lift(() => ExrReader.OpenSource(new PositionedSource(file))))
                .Bind(static opened => IO.lift(ExrSource.Opened(opened.ParseHeader()).Map(_ => opened))), (opened, read) => Into(read(opened)));

        Fin<Unit> Into(ReaderResult<Part> result)
            => ExrSource.Opened(result).Map(pixels => destinations.Iter(target => ignore(target.Paint(header, pixels.GetLevel(0, 0)))));
    }

    private static Func<ExrReader, ReaderResult<Part>>[] Reads(ExrReader parsed, int part, Header header) {
        return header.IsTiled
            ? [.. Enumerable.Range(0, parsed.GetNumBlocks(part)).Select(index => parsed.GetBlockInfo(part, index))
                .Where(static block => block is { LevelX: 0, LevelY: 0 })
                .Select(Func<ExrReader, ReaderResult<Part>> (block) => reader => reader.ReadTile(part, block.TileX, block.TileY))]
            : [.. Scanlines()];

        IEnumerable<Func<ExrReader, ReaderResult<Part>>> Scanlines() {
            Box2i data = header.DataWindow;
            int rows = int.Max(32, (int)parsed.GetBlockInfo(part, 0).Region.Height);
            return Enumerable.Sequence((long)data.MinY, data.MaxY, rows).Select(Func<ExrReader, ReaderResult<Part>> (top) => reader =>
                reader.ReadScanlines(part, (int)top, (int)long.Min(rows, data.MaxY - top + 1)));
        }
    }

    private static Unit Painted(PartLevel level, Header header, ExrLayout layout, Memory2D<Vector4> canvas, Memory2D<uint> exact) {
        Box2i data = header.DataWindow;
        int top = (int)((long)level.Region.MinY - data.MinY);
        int left = (int)((long)level.Region.MinX - data.MinX);
        int height = (int)level.Height;
        int width = (int)level.Width;
        if (layout.ExactUInt32 is { } source)
            CopyUInt32(level, source, exact.Span.Slice(top, left, height, width));

        Span2D<Vector4> destination = canvas.Span.Slice(top, left, height, width);
        return BitConverter.IsLittleEndian && !layout.LuminanceChroma && layout.Samples.ForAll(static held => held.Source is null or { XSampling: 1, YSampling: 1 })
            ? CopySamples(level, layout, destination) : Converted(header, level, layout, destination);
    }

    private static void CopyUInt32(PartLevel level, Channel source, Span2D<uint> destination) {
        ReadOnlySpan<byte> bytes = level.GetChannel(source.Name).Data;
        if (source is { XSampling: 1, YSampling: 1 } && BitConverter.IsLittleEndian) {
            MemoryMarshal.Cast<byte, uint>(bytes).AsSpan2D(destination.Height, destination.Width).CopyTo(destination);
            return;
        }

        Box2i region = level.Region;
        long firstX = First(region.MinX, source.XSampling);
        long firstY = First(region.MinY, source.YSampling);
        int stride = firstX > region.MaxX ? 0 : (int)((region.MaxX - firstX) / source.XSampling + 1);
        for (int row = 0; row < destination.Height && !bytes.IsEmpty; row++) {
            long start = long.Max(0, (region.MinY + (long)row - firstY) / source.YSampling) * stride;
            Span<uint> line = destination.GetRowSpan(row);
            for (int column = 0; column < line.Length; column++) {
                long sample = start + long.Max(0, (region.MinX + (long)column - firstX) / source.XSampling);
                line[column] = BinaryPrimitives.ReadUInt32LittleEndian(bytes[(int)(sample * sizeof(uint))..]);
            }
        }

        static long First(int minimum, int step) => minimum + ((long)step - minimum % step) % step;
    }

    private static Unit CopySamples(PartLevel level, ExrLayout layout, Span2D<Vector4> destination) {
        bool convert = layout.Samples.Exists(static sample => sample.Source?.PixelType is PixelType.UInt or PixelType.Half);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(convert ? checked(destination.Width * destination.Height) : 0);
        for (int component = 0; component < layout.Samples.Count; component++) {
            Channel? source = layout.Samples[component].Source;
            ReadOnlySpan<byte> bytes = source is null ? [] : level.GetChannel(source.Name).Data;
            ReadOnlySpan<float> column = source?.PixelType switch {
                PixelType.Float => MemoryMarshal.Cast<byte, float>(bytes),
                PixelType.UInt => Singles<uint>(bytes, samples.Span),
                PixelType.Half => Singles<Half>(bytes, samples.Span),
                null => [],
            };

            for (int y = 0; y < destination.Height; y++) {
                RefEnumerable<float> row = MemoryMarshal.Cast<Vector4, float>(destination.GetRowSpan(y)).AsSpan2D(destination.Width, 4).GetColumn(component);
                if (source is null)
                    row.Fill(component is 3 ? 1f : 0f);
                else
                    column.Slice(y * destination.Width, destination.Width).CopyTo(row);
            }
        }

        return unit;

        static Span<float> Singles<T>(scoped ReadOnlySpan<byte> bytes, Span<float> samples) where T : unmanaged, INumberBase<T> {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes), samples);
            return samples;
        }
    }

    private static Unit Converted(Header header, PartLevel level, ExrLayout layout, Span2D<Vector4> destination) {
        Part selected = new(
            new Header(PartType.Scanline, level.Region, layout.Samples.Map(static held => held.Source is { } source
                ? new Channel(held.Name, source.PixelType, source.XSampling, source.YSampling, source.PerceptuallyLinear)
                : new Channel(held.Name, PixelType.Half)), chromaticities: header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, layout.Samples.Map((held, component) => held.Source is { } source
                ? new ChannelBuffer(held.Name, source.PixelType, level.GetChannel(source.Name).Data)
                : new ChannelBuffer(held.Name, PixelType.Half, MemoryMarshal.AsBytes(
                    Enumerable.Repeat(component is 3 ? Half.One : Half.Zero, checked((int)(level.Width * level.Height))).ToArray().AsSpan()))))],
            isComplete: true);
        InterleavedFloatImage samples = layout.LuminanceChroma ? PartConversion.LuminanceChromaToRgbaFloat(selected) : PartConversion.ToInterleavedFloat(selected);
        MemoryMarshal.Cast<float, Vector4>(samples.Data).AsSpan2D(samples.Height, samples.Width).CopyTo(destination);
        return unit;
    }
}
