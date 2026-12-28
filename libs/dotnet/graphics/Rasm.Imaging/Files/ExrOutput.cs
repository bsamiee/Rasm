using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrOutput {
    private static readonly WriterLimits s_limits = new(maximumUncompressedBlockByteCount: System.Array.MaxLength, maximumEncodedBlockByteCount: System.Array.MaxLength);

    private sealed record LayerPlan(ExrLayer<PixelReader> Source, bool Colored, OutputDepth Depth, Seq<Channel> Channels) {
        internal static LayerPlan Of(ExrLayer<PixelReader> source, OutputDepth color) {
            bool colored = source is { Channels.Alpha.IsSome: true, Pixels.Content: PixelContent.Colors };
            OutputDepth depth = source.Depth.IfNone(colored ? color : OutputDepth.Float32);
            PixelType type = source is { Channels.Names.Count: 1, Pixels.Integers: true } ? PixelType.UInt : depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float;
            return new(source, colored, depth, source.Channels.Names.Map(name => new Channel(source.Name.Match(layer => $"{layer}.{name}", () => name), type)).Strict());
        }

        internal bool Integers => Channels[0].PixelType is PixelType.UInt;

        internal Rows Rows(PixelFrame frame, Rectangle region) {
            (int row, int column) = (region.Y - frame.Origin.Y, region.X - frame.Origin.X);
            return new(frame.View.Slice(row, column, region.Height, region.Width),
                Integers ? frame.UInt32Samples.Map(samples => samples.Slice(row, column, region.Height, region.Width)).IfNone(default(ReadOnlyMemory2D<uint>)) : default,
                Colored ? frame.Content : new PixelContent.Values());
        }

        internal void Pack(Rows rows, Rectangle block, List<ChannelBuffer> channels) {
            int count = block.Width * block.Height;
            using SpanOwner<byte> bytes = SpanOwner<byte>.Allocate(sizeof(uint) * count);
            if (Integers) {
                rows.Integers.Span.Slice(block.Y, block.X, block.Height, block.Width).CopyTo(MemoryMarshal.Cast<byte, uint>(bytes.Span));
                channels.Add(new ChannelBuffer(Channels[0].Name, PixelType.UInt, bytes.Span));
                return;
            }

            Action<ReadOnlySpan<Vector4>, Span<Vector4>> convert = rows.Content.To(Source.Channels.Alpha.IfNone(AlphaConvention.Straight));
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(block.Width);
            using SpanOwner<float> samples = SpanOwner<float>.Allocate(Channels.Count * count);
            Span2D<float> planes = samples.Span.AsSpan2D(Channels.Count * block.Height, block.Width);
            for (int row = 0; row < block.Height; row++) {
                convert(rows.Pixels.Span.GetRowSpan(block.Y + row).Slice(block.X, block.Width), line.Span);
                for (int component = 0; component < Channels.Count; component++)
                    MemoryMarshal.Cast<Vector4, float>(line.Span).AsSpan2D(block.Width, 4).GetColumn(component).CopyTo(planes.GetRowSpan(component * block.Height + row));
            }

            for (int component = 0; component < Channels.Count; component++) {
                Span<byte> encoded = bytes.Span[..(Depth.SampleBytes * count)];
                Depth.Encode(samples.Span.Slice(component * count, count), encoded);
                channels.Add(new ChannelBuffer(Channels[component].Name, Channels[component].PixelType, encoded));
            }
        }
    }

    private sealed record PartPlan(int Index, Header Header, Seq<LayerPlan> Layers) {
        internal int Lines { get; init; }
        internal int Blocks { get; init; }

        internal Seq<Reduction> Reductions()
            => Header.Tiles is { LevelMode: TileLevelMode.MipmapLevels }
                ? toSeq(Enumerable.Range(1, BitOperations.Log2((uint)long.Max(Header.DataWindow.Width, Header.DataWindow.Height))))
                    .Map(level => new Reduction(Layers, Size(level - 1), Size(level), Lines)).Strict()
                : [];

        internal int First(int level)
            => Enumerable.Range(0, level).Select(Size).Sum(size => (1 + ((size.Width - 1) / (int)(Header.Tiles?.TileSizeX ?? 1u))) * (1 + ((size.Height - 1) / Lines)));

        private (int Width, int Height) Size(int level) => ((int)long.Max(1L, Header.DataWindow.Width >> level), (int)long.Max(1L, Header.DataWindow.Height >> level));
    }

    [Description("A file under way behind its headers and an empty chunk table. Chunks follow in the order they come")]
    private sealed class Chunks(Stream stream, long origin, bool multipart, Seq<PartPlan> parts) {
        private readonly long[] _table = new long[parts.Sum(static part => part.Blocks)];
        private readonly long _end = stream.Position;

        internal async ValueTask<Fin<Unit>> Stored(int part, int block, ImmutableArray<int> place, ReadOnlyMemory<byte> chunk, CancellationToken token) {
            int entry = parts.Take(part).Sum(static held => held.Blocks) + block;
            if (_table[entry] is not 0L) return Fault.Of(ImagingReason.Repeated, (part, block));

            _table[entry] = stream.Position - origin;
            await stream.WriteAsync(MemoryMarshal.AsBytes<int>([.. multipart ? [part] : System.Array.Empty<int>(), .. place]).ToArray(), token).ConfigureAwait(false);
            await stream.WriteAsync(chunk, token).ConfigureAwait(false);
            return unit;
        }

        internal IO<Unit> Ended
            => IO.lift(Fault.Unless(!_table.Contains(0L), ImagingReason.Refused, _table.Count(static offset => offset is 0L))).Bind(_ => IO.liftVAsync(async environment => {
                long after = stream.Position;
                byte[] table = MemoryMarshal.AsBytes<long>(_table).ToArray();
                stream.Position = _end - table.Length;
                await stream.WriteAsync(table, environment.Token).ConfigureAwait(false);
                stream.Position = after;
                await stream.FlushAsync(environment.Token).ConfigureAwait(false);
                return unit;
            }));
    }

    [Description("Compresses a block as the one tile of a file in memory, as a writer compresses the blocks of a file one after another")]
    private sealed class Lane : IDisposable {
        private readonly ExrContext _context = new();
        private readonly MemoryStream _file = new();

        internal List<ChannelBuffer> Channels { get; } = [];
        internal Fin<ReadOnlyMemory<byte>> Chunk { get; private set; } = ReadOnlyMemory<byte>.Empty;

        internal void Compress(Header header, Size block) {
            _file.SetLength(0L);
            using StreamDataSink sink = new(_file, leaveOpen: true);
            using ExrWriter writer = ExrWriter.OpenSink(sink, new WriterOptions(s_limits, context: _context));
            _ = writer.AddPart(new Header(PartType.Tiled, new Box2i(0, 0, block.Width - 1, block.Height - 1), header.Channels, header.Compression,
                tiles: new TileDescription((uint)block.Width, (uint)block.Height)));
            Chunk = from begun in Succeeded(writer.Begin())
                    let start = (int)_file.Length + (4 * sizeof(int))
                    from written in Succeeded(writer.WriteTile(0, 0, 0, 0, 0, Channels))
                    select (ReadOnlyMemory<byte>)_file.GetBuffer().AsMemory(start..(int)_file.Length);
        }

        public void Dispose() {
            _context.Dispose();
            _file.Dispose();
        }
    }

    private sealed record Rows(ReadOnlyMemory2D<Vector4> Pixels, ReadOnlyMemory2D<uint> Integers, PixelContent Content) {
        internal Rectangle Area => Pixels.IsEmpty ? new(0, 0, Integers.Width, Integers.Height) : new(0, 0, Pixels.Width, Pixels.Height);
    }

    private sealed class Reduction(Seq<LayerPlan> layers, (int Width, int Height) full, (int Width, int Height) half, int multiple) : IDisposable {
        private readonly ImmutableArray<(LayerPlan Plan, StreamingImageResizer Resizer, ArrayPoolBufferWriter<Vector4> Pixels, ArrayPoolBufferWriter<uint> Integers)> _layers = [.. layers.Map(layer => (
            layer, new StreamingImageResizer(full.Width, full.Height, half.Width, half.Height, 4, PixelType.Float, ResizeFilter.Box),
            new ArrayPoolBufferWriter<Vector4>(), new ArrayPoolBufferWriter<uint>()))];
        private int _top;
        private int _taken;

        internal Option<(int Top, Seq<Rows> Rows)> Reduced(int top, Seq<Rows> source) {
            _ = Parallel.For(0, _layers.Length, index => {
                (LayerPlan plan, StreamingImageResizer resizer, ArrayPoolBufferWriter<Vector4> pixels, ArrayPoolBufferWriter<uint> integers) = _layers[index];
                Drop(pixels, _taken * half.Width);
                Drop(integers, _taken * half.Width);
                if (plan.Integers) Picked(top, source[index].Integers.Span, _top + _taken, integers);
                else Averaged(top, source[index], resizer, pixels);
            });
            int held = _layers.Min(static layer => int.Max(layer.Pixels.WrittenCount, layer.Integers.WrittenCount)) / half.Width;
            (_top, _taken) = (_top + _taken, _top + _taken + held == half.Height ? held : held / multiple * multiple);
            return _taken is 0 ? None : Some((_top, source.Map((rows, index) => new Rows(
                _layers[index].Plan.Integers ? default : _layers[index].Pixels.WrittenMemory[..(_taken * half.Width)].AsMemory2D(_taken, half.Width),
                _layers[index].Plan.Integers ? _layers[index].Integers.WrittenMemory[..(_taken * half.Width)].AsMemory2D(_taken, half.Width) : default,
                rows.Content.WithAlpha(AlphaConvention.Associated))).Strict()));
        }

        private void Averaged(int top, Rows source, StreamingImageResizer resizer, ArrayPoolBufferWriter<Vector4> pixels) {
            Action<ReadOnlySpan<Vector4>, Span<Vector4>> associate = source.Content.To(AlphaConvention.Associated);
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(full.Width);
            for (int row = 0; row < source.Pixels.Height; row++) {
                associate(source.Pixels.Span.GetRowSpan(row), line.Span);
                resizer.PushRow(top + row, MemoryMarshal.Cast<Vector4, float>(line.Span));
                while (!resizer.IsComplete && resizer.PullRow(MemoryMarshal.Cast<Vector4, float>(pixels.GetSpan(half.Width)[..half.Width]), out _) is ExrResult.Success)
                    pixels.Advance(half.Width);
            }
        }

        private void Picked(int top, ReadOnlySpan2D<uint> source, int first, ArrayPoolBufferWriter<uint> integers) {
            for (int y = first + (integers.WrittenCount / half.Width); y < half.Height && (long)y * full.Height / half.Height < (long)top + source.Height; y++) {
                ReadOnlySpan<uint> row = source.GetRowSpan((int)((long)y * full.Height / half.Height) - top);
                Span<uint> picked = integers.GetSpan(half.Width)[..half.Width];
                for (int x = 0; x < picked.Length; x++)
                    picked[x] = row[(int)((long)x * full.Width / half.Width)];
                integers.Advance(half.Width);
            }
        }

        private static void Drop<T>(ArrayPoolBufferWriter<T> rows, int count) {
            if (count is 0 || rows.WrittenCount is 0) return;
            using SpanOwner<T> kept = SpanOwner<T>.Allocate(rows.WrittenCount - count);
            rows.WrittenSpan[count..].CopyTo(kept.Span);
            rows.Clear();
            kept.Span.CopyTo(rows.GetSpan(int.Max(1, kept.Length)));
            rows.Advance(kept.Length);
        }

        public void Dispose() => _layers.AsIterable().Iter(static layer => {
            layer.Resizer.Dispose();
            layer.Pixels.Dispose();
            layer.Integers.Dispose();
        });
    }

    // --- [PLANNING]

    private static Fin<Seq<PartPlan>> Planned(PictureFile.Exr file, FileMetadata metadata)
        => from floating in Fault.Unless(file.Layers.Choose(static layer => layer.Depth).Add(file.Depth).ForAll(static depth => depth.Levels.IsNone), ImagingReason.Unsupported, file.Depth)
           from tiled in Fault.Unless(file.Tiles.ForAll(static tiles => tiles.Edge > 0), ImagingReason.Range, file.Tiles)
           from canvas in PixelReader.Canvas(file.Layers.Map(static layer => layer.Pixels))
           from linear in Fault.Unless(canvas.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, canvas.Encoding)
           let first = metadata with { Fields = metadata.Fields.AddOrUpdateRange(file.Fields.ToSeq()) }
           from parts in (file.Multipart ? file.Layers.Map(static layer => Seq(layer)) : Seq(file.Layers)).Map(static (layers, index) => (Layers: layers, Index: index))
               .Traverse(part => Planned(file, part.Index, part.Layers, canvas.Encoding, part.Index is 0 ? first : metadata, part.Index is 0 ? file.Attributes : [])).As()
           select parts;

    private static Fin<PartPlan> Planned(PictureFile.Exr file, int index, Seq<ExrLayer<PixelReader>> sources, Option<ColorEncoding> encoding, FileMetadata metadata, Seq<HeaderAttribute> attributes)
        => from sized in sources.Traverse(static source => Fault.Unless(source.Channels.Names.Count is >= 1 and <= 4, ImagingReason.Range, source.Channels.Names)).As()
           let shape = sources[0].Pixels
           from aligned in Fault.Unless(sources.ForAll(layer => layer.Pixels.Window == shape.Window), ImagingReason.Mismatch, sources.Map(static layer => layer.Pixels.Window))
           from layers in Try.lift(() => sources.Map(layer => LayerPlan.Of(layer, file.Depth)).Strict()).Run().MapFail(error => Refused(error, sources))
           let colored = layers.Exists(static layer => layer.Colored)
           from matched in Fault.Unless(!colored || layers.ForAll(static layer => layer.Source.Channels.Alpha.IsNone || layer.Colored), ImagingReason.Mismatch,
               sources.Map(static layer => (layer.Name, layer.Pixels.Content)))
           from header in Try.lift(() => ExrHeader.Describe(layers.Bind(static layer => layer.Channels), file, shape, file.Multipart ? sources[0].Name : None, encoding, colored,
               lossless: !layers.ForAll(static layer => layer.Colored), metadata, attributes)).Run().MapFail(error => Refused(error, sources))
           select new PartPlan(index, header, layers);

    private static Error Refused(Error error, Seq<ExrLayer<PixelReader>> sources) => Fault.Contextualize(error, ImagingReason.Refused, sources.Map(static layer => layer.Name));

    // --- [WRITING]

    internal static IO<Unit> Write(PictureFile.Exr file, FileMetadata metadata, Stream stream)
        => Opened(file, metadata, stream, static (chunks, parts) => Stored(chunks, parts.Map(static part => (part, part.Layers.Map(static layer => layer.Source.Pixels).Strict())).Strict()));

    internal static IO<Unit> Write(PictureFile.Exr file, FileMetadata metadata, Stream stream, Func<Func<int, PixelReader, IO<Unit>>, IO<Unit>> produce)
        => Opened(file, metadata, stream, (chunks, parts) => produce((index, pixels) =>
            from declared in IO.lift(file.Layers.At(index).Map(static layer => layer.Pixels).ToFin(Fault.Of(ImagingReason.NoSamples, index)))
            from alone in IO.lift(Fault.Unless(file.Multipart || file.Layers.Count is 1, ImagingReason.Unsupported, file.Multipart))
            from matched in IO.lift(Fault.Unless(
                (declared.Extent, declared.Window, declared.Content, declared.Integers) == (pixels.Extent, pixels.Window, pixels.Content, pixels.Integers),
                ImagingReason.Mismatch, (pixels.Extent, pixels.Window), index))
            from stored in Stored(chunks, Seq((parts[index], Seq(pixels))))
            select stored));

    private static IO<Unit> Opened(PictureFile.Exr file, FileMetadata metadata, Stream stream, Func<Chunks, Seq<PartPlan>, IO<Unit>> store)
        => from parts in IO.lift(Planned(file, metadata))
           from origin in IO.lift(() => stream.Position)
           from begun in IO.lift(() => new StreamDataSink(stream, origin, leaveOpen: true)).Using(sink =>
               IO.lift(() => ExrWriter.OpenAsyncSink(sink, new WriterOptions(s_limits, forceMultipart: file.Multipart))).Using(writer =>
                   from added in IO.lift(() => parts.Iter(part => ignore(writer.AddPart(part.Header))))
                   from written in IO.liftVAsync(environment => writer.BeginAsync(environment.Token))
                   from succeeded in IO.lift(Succeeded(written))
                   from laid in IO.lift(() => parts.Map((PartPlan part) => part with {
                       Lines = (int)(part.Header.Tiles?.TileSizeY ?? writer.GetBlockInfo(part.Index, 0).Region.Height),
                       Blocks = writer.GetNumBlocks(part.Index),
                   }).Strict())
                   select laid))
           from chunks in IO.lift(() => new Chunks(stream, origin, file.Multipart, begun))
           from stored in store(chunks, begun)
           from ended in chunks.Ended
           select ended;

    private static IO<Unit> Stored(Chunks chunks, Seq<(PartPlan Plan, Seq<PixelReader> Pixels)> parts) {
        int streams = parts.Sum(static part => part.Pixels.Count);
        return parts.MapM(part =>
                from reductions in part.Plan.Reductions().MapM(static reduction => use(() => reduction))
                let window = part.Pixels[0].Window
                select (part.Plan, part.Pixels, Window: window, Reductions: reductions, Rows: PixelReader.Rows(window.Width, streams, part.Plan.Lines)))
            .Bind(sources => Enumerable.Range(0, sources.Map(static source => 1 + ((source.Window.Height - 1) / source.Rows)).Max(0))
                .SelectMany(_ => sources, static (band, source) => (Source: source, Top: (long)band * source.Rows)).Where(static row => row.Top < row.Source.Window.Height)
                .IterM(row => {
                    (int top, Rectangle window) = ((int)row.Top, row.Source.Window);
                    Rectangle region = new(window.X, window.Y + top, window.Width, int.Min(row.Source.Rows, window.Height - top));
                    return row.Source.Pixels.MapM(pixels => pixels.Covering(region)).Bind(frames => Stored(chunks, row.Source.Plan, 0, top,
                        row.Source.Plan.Layers.Map((layer, index) => layer.Rows(frames[index], region)).Strict(), row.Source.Reductions));
                }))
            .Bracket();
    }

    private static IO<Unit> Stored(Chunks chunks, PartPlan part, int level, int top, Seq<Rows> rows, Seq<Reduction> below)
        => from written in Blocks(chunks, part, level, top, rows)
           from reduced in below.Head.Match(
               Some: next => IO.lift(() => next.Reduced(top, rows)).Bind(ready => ready.Match(
                   Some: band => Stored(chunks, part, level + 1, band.Top, band.Rows, below.Tail),
                   None: static () => unitIO)),
               None: static () => unitIO)
           select reduced;

    private static IO<Unit> Blocks(Chunks chunks, PartPlan part, int level, int top, Seq<Rows> rows) {
        Rectangle area = rows[0].Area;
        int width = (int)(part.Header.Tiles?.TileSizeX ?? (uint)area.Width);
        int across = 1 + ((area.Width - 1) / width);
        return Kernels.Ordered(across * (1 + ((area.Height - 1) / part.Lines)), use(static () => new Lane()),
            (index, lane) => {
                lane.Channels.Clear();
                Rectangle block = Rectangle.Intersect(area, new Rectangle(index % across * width, index / across * part.Lines, width, part.Lines));
                for (int layer = 0; layer < rows.Count; layer++)
                    part.Layers[layer].Pack(rows[layer], block, lane.Channels);
                lane.Compress(part.Header, block.Size);
            },
            (index, lane, token) => lane.Chunk.Match(
                Succ: chunk => {
                    (int column, int row) = (index % across, (top / part.Lines) + (index / across));
                    return chunks.Stored(part.Index, part.First(level) + (row * across) + column,
                        part.Header.IsTiled ? [column, row, level, level] : [part.Header.DataWindow.MinY + (row * part.Lines)], chunk, token);
                },
                Fail: static error => new ValueTask<Fin<Unit>>(error)));
    }

    private static Fin<Unit> Succeeded(WriterResult result)
        => Fault.Unless(result.IsSuccess, ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));
}
