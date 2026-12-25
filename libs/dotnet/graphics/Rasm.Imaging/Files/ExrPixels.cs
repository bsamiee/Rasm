using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Pixels;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrPixels {
    internal static IO<Seq<PixelFrame>> Read(ExrReader reader, SafeFileHandle file, int part, Header header, Seq<ExrLayout> layouts)
        => from extent in IO.lift(ExrHeader.Extent(header.DisplayWindow))
           from size in IO.lift(ExrHeader.Extent(header.DataWindow))
           let origin = new Point(int.CreateChecked((long)header.DataWindow.MinX - header.DisplayWindow.MinX),
               int.CreateChecked((long)header.DataWindow.MinY - header.DisplayWindow.MinY))
           let targets = layouts.Map(layout => (
               Layout: layout,
               Pixels: GC.AllocateUninitializedArray<Vector4>(size.Width * size.Height),
               Exact: layout.ExactUInt32.Map(_ => new Memory2D<uint>(new uint[size.Width * size.Height], size.Height, size.Width)))).Strict()
           let painted = fun((ReaderResult<Part> result) => ExrSource.Opened(result).Map(decoded => targets.Iter(target =>
               Paint(header, decoded.GetLevel(0, 0), target.Layout, new Memory2D<Vector4>(target.Pixels, size.Height, size.Width), target.Exact))))
           from read in layouts.Exists(static layout => layout.Subsampled)
               ? IO.liftVAsync(environment => reader.ReadPartAsync(part, environment.Token)).Bind(result => IO.lift(painted(result)))
               : Kernels.Banded(Blocks(reader, part, header), Opened(file), (opened, block) => painted(block(opened)))
           select targets.Map(target => new PixelFrame(origin, size, extent, ExrHeader.Content(header, target.Layout.Alpha), target.Pixels,
               target.Exact.Map(static exact => (ReadOnlyMemory2D<uint>)exact))).Strict();

    private static IO<ExrReader> Opened(SafeFileHandle file)
        => use(() => ExrReader.OpenSource(
                new StreamDataSource(new FileStream(new SafeFileHandle(file.DangerousGetHandle(), ownsHandle: false), FileAccess.Read, bufferSize: 0)),
                new ReaderOptions(leaveOpen: false)))
            .Bind(static reader => IO.lift(() => ExrSource.Opened(reader.ParseHeader()).Map(_ => reader)));

    private static Func<ExrReader, ReaderResult<Part>>[] Blocks(ExrReader parsed, int part, Header header) {
        Box2i data = header.DataWindow;
        long rows = long.Max(32, parsed.GetBlockInfo(part, 0).Region.Height);
        return header.IsTiled
            ? [.. Enumerable.Range(0, parsed.GetNumBlocks(part)).Select(index => parsed.GetBlockInfo(part, index))
                .Where(static block => block is { LevelX: 0, LevelY: 0 })
                .Select(Func<ExrReader, ReaderResult<Part>> (block) => reader => reader.ReadTile(part, block.TileX, block.TileY))]
            : [.. Enumerable.Sequence((long)data.MinY, data.MaxY, rows)
                .Select(Func<ExrReader, ReaderResult<Part>> (top) => reader => reader.ReadScanlines(part, (int)top, (int)long.Min(rows, data.MaxY - top + 1)))];
    }

    private static void Paint(Header header, PartLevel level, ExrLayout layout, Memory2D<Vector4> pixels, Option<Memory2D<uint>> exact) {
        int top = (int)((long)level.Region.MinY - header.DataWindow.MinY);
        int left = (int)((long)level.Region.MinX - header.DataWindow.MinX);
        (int height, int width) = ((int)level.Height, (int)level.Width);
        _ = exact.Iter(canvas => layout.ExactUInt32.Iter(source => {
            ReadOnlySpan<uint> samples = source is { XSampling: 1, YSampling: 1 }
                ? MemoryMarshal.Cast<byte, uint>(level.GetChannel(source.Name).Data)
                : MemoryMarshal.Cast<float, uint>(PartConversion.ToInterleavedFloat(Selected(header, level, [(source.Name, source)], PixelType.Float)).Data);
            samples.AsSpan2D(height, width).CopyTo(canvas.Span.Slice(top, left, height, width));
        }));
        Span2D<Vector4> destination = pixels.Span.Slice(top, left, height, width);
        if (!layout.LuminanceChroma && !layout.Subsampled) {
            CopySamples(level, layout, destination);
            return;
        }

        Part selected = Selected(header, level, layout.Samples);
        InterleavedFloatImage converted = layout.LuminanceChroma ? PartConversion.LuminanceChromaToRgbaFloat(selected) : PartConversion.ToInterleavedFloat(selected);
        MemoryMarshal.Cast<float, Vector4>(converted.Data).AsSpan2D(height, width).CopyTo(destination);
    }

    private static void CopySamples(PartLevel level, ExrLayout layout, Span2D<Vector4> destination) {
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(destination.Width * destination.Height));
        for (int component = 0; component < layout.Samples.Count; component++) {
            Channel? source = layout.Samples[component].Source;
            ReadOnlySpan<byte> bytes = source is null ? [] : level.GetChannel(source.Name).Data;
            ReadOnlySpan<float> plane = source?.PixelType switch {
                PixelType.Float => MemoryMarshal.Cast<byte, float>(bytes),
                PixelType.UInt => Singles<uint>(bytes, samples.Span),
                PixelType.Half => Singles<Half>(bytes, samples.Span),
                null => Filled(samples.Span, component is 3 ? 1f : 0f),
            };
            for (int y = 0; y < destination.Height; y++)
                plane.Slice(y * destination.Width, destination.Width)
                    .CopyTo(MemoryMarshal.Cast<Vector4, float>(destination.GetRowSpan(y)).AsSpan2D(destination.Width, 4).GetColumn(component));
        }

        static Span<float> Singles<T>(scoped ReadOnlySpan<byte> bytes, Span<float> samples) where T : unmanaged, INumberBase<T> {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes), samples);
            return samples;
        }

        static Span<float> Filled(Span<float> samples, float value) {
            samples.Fill(value);
            return samples;
        }
    }

    private static Part Selected(Header header, PartLevel level, Seq<(string Name, Channel? Source)> samples, PixelType? read = null)
        => new(
            new Header(PartType.Scanline, level.Region, samples.Map(held => held.Source is { } source
                ? new Channel(held.Name, read ?? source.PixelType, source.XSampling, source.YSampling, source.PerceptuallyLinear)
                : new Channel(held.Name, PixelType.Half)), chromaticities: header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, samples.Map((held, component) => held.Source is { } source
                ? new ChannelBuffer(held.Name, read ?? source.PixelType, level.GetChannel(source.Name).Data)
                : new ChannelBuffer(held.Name, PixelType.Half, MemoryMarshal.AsBytes(
                    Enumerable.Repeat(component is 3 ? Half.One : Half.Zero, checked((int)(level.Width * level.Height))).ToArray().AsSpan()))))],
            isComplete: true);
}
