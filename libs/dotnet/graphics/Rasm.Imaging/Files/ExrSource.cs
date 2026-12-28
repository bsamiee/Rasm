using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ExrSource {
    private sealed record Decoding(ExrLayout Layout, PixelExtent Size) {
        internal Vector4[] Samples { get; } = GC.AllocateUninitializedArray<Vector4>(Size.Width * Size.Height);
        internal Option<Memory2D<uint>> Integers { get; }
            = Layout.Integers.Map(_ => new Memory2D<uint>(GC.AllocateUninitializedArray<uint>(Size.Width * Size.Height), Size.Height, Size.Width));

        internal Memory2D<Vector4> Pixels => new(Samples, Size.Height, Size.Width);
    }

    private sealed record Lanes(Channel Source, Seq<(Memory2D<Vector4> Pixels, int Component)> Pixels, Seq<Memory2D<uint>> Integers);

    private static readonly ReaderLimits s_limits = new(
        maximumCompressedBlockByteCount: System.Array.MaxLength, maximumUncompressedBlockByteCount: System.Array.MaxLength, maximumMaterializedByteCount: long.MaxValue);

    private readonly ExrReader _reader;
    private readonly IO<ExrReader> _opened;
    private readonly Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> _groups;

    public Seq<Header> Parts { get; }

    private ExrSource(ExrReader reader, IO<ExrReader> opened, FileGeneration generation) {
        (_reader, _opened) = (reader, opened);
        Parts = toSeq(Enumerable.Range(0, reader.NumParts)).Map(reader.GetHeader).Strict();
        _groups = Parts.Map((header, index) => (Header: header, Index: index)).Bind(part => Groups(part.Header, part.Index, generation)).Strict();
    }

    public Seq<ExrPlane> Planes => _groups.Map(static group => group.Plane);
    public Seq<string> Layers => Planes.Bind(static plane => plane.PartName.ToSeq() + plane.Layer.ToSeq()).Distinct().Strict();
    public FileMetadata Metadata => ExrHeader.Metadata(Parts[0]);

    // --- [OPENING]

    internal static IO<T> Open<T>(ImageBytes bytes, Func<ExrSource, IO<T>> read)
        => bytes switch {
            FileStream file => Open(() => ExrReader.OpenSource(
                new StreamDataSource(new FileStream(new SafeFileHandle(file.SafeFileHandle.DangerousGetHandle(), ownsHandle: false), FileAccess.Read, bufferSize: 0)),
                new ReaderOptions(s_limits, leaveOpen: false)), FileGeneration.Of(file.SafeFileHandle), read),
            ReadOnlyMemory<byte> data => Open(() => ExrReader.OpenMemory(data, new ReaderOptions(s_limits)), new FileGeneration(data.Length, default, default), read),
        };

    private static IO<T> Open<T>(Func<ExrReader> open, FileGeneration generation, Func<ExrSource, IO<T>> read) {
        IO<ExrReader> opened = use(open).Bind(static reader => IO.lift(() => Succeeded(reader.ParseHeader()).Map(_ => reader)));
        return opened.Bind(reader => IO.lift(() => new ExrSource(reader, opened, generation))).Bind(read).Bracket();
    }

    // --- [READING]

    public IO<Part> ReadPart(int part)
        => IO.liftVAsync(environment => _reader.ReadPartAsync(part, environment.Token))
            .Bind(static result => IO.lift(Succeeded(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status)))));

    public IO<PixelFrame> Read(Option<string> name = default, Option<Rectangle> region = default)
        => IO.lift(toSeq(_groups.Where(group => name.ForAll(layer => group.Plane.Name == Some(layer) || group.Plane.PartName == Some(layer)))
                .OrderBy(static group => group.Plane.Deep)
                .ThenBy(group => name.Exists(layer => group.Plane.Layer != Some(layer)))
                .ThenByDescending(static group => group.Layout.IsSome))
            .Head.ToFin(Fault.Of(ImagingReason.NoSamples, name))
            .Bind(static group => Flat(group.Plane, Whole(group.Channels, group.Layout)))).Bind(view => Decoded(view, region, 0));

    public IO<PixelFrame> Read(ExrPlane plane, Option<string> channel = default, Option<Rectangle> region = default, int level = 0)
        => IO.lift(Viewed(plane, channel, level)).Bind(view => Decoded(view, region, level));

    public IO<Seq<PixelFrame>> Read(Seq<(ExrPlane Plane, ExrChannels Layout)> selection, Option<Rectangle> region = default, int level = 0)
        => IO.lift(selection.Traverse(request =>
            from resolved in Resolved(request.Plane, level)
            from layout in ExrLayout.Exact(request.Layout, resolved.Channels)
            from view in Flat(resolved.Plane, layout)
            select view).As()).Bind(views => Decoded(views, region, level));

    public Fin<PixelStream> Stream(ExrPlane plane, Option<string> channel = default, int level = 0)
        => from view in Viewed(plane, channel, level)
           from canvas in Canvas(Parts[view.Part], level)
           select new PixelStream(canvas.Extent, canvas.Window, ExrHeader.Content(Parts[view.Part], view.Layout.Alpha), region => Decoded(view, region, level)) {
               Integers = view.Layout.Integers.IsSome,
           };

    // --- [SELECTION]

    private static Option<ExrLayout> Whole(Seq<Channel> channels, Option<ExrLayout> layout) => layout | channels.Head.Map(ExrLayout.Scalar);

    private static Fin<(int Part, ExrLayout Layout)> Flat(ExrPlane plane, Option<ExrLayout> layout)
        => plane.Deep ? Fault.Of(ImagingReason.Unsupported, plane.Name)
            : layout.ToFin(Fault.Of(ImagingReason.NoSamples, plane)).Map(held => (plane.Part, held));

    private Fin<(int Part, ExrLayout Layout)> Viewed(ExrPlane plane, Option<string> channel, int level)
        => Resolved(plane, level).Bind(resolved => Flat(resolved.Plane, channel.Match(
            Some: name => resolved.Channels.Find(held => string.Equals(held.Name, name, StringComparison.Ordinal)).Map(ExrLayout.Scalar),
            None: () => Whole(resolved.Channels, resolved.Layout))));

    private Fin<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Resolved(ExrPlane plane, int level)
        => from held in _groups.Find(group => group.Plane.Part == plane.Part && group.Plane.Layer == plane.Layer).ToFin(Fault.Of(ImagingReason.NoSamples, plane))
           from matched in Fault.Unless(held.Plane.PartName == plane.PartName && held.Plane.Channels == plane.Channels
               && plane.DisplayExtent.ForAll(extent => held.Plane.DisplayExtent == Some(extent))
               && plane.Generation.ForAll(generation => held.Plane.Generation == Some(generation) && held.Plane.Content == plane.Content),
               ImagingReason.Mismatch, plane)
           from reached in Fault.Unless(level >= 0 && level<held.Plane.Levels, ImagingReason.Range, level)
           select held;

    private static Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Groups(Header header, int part, FileGeneration generation)
        => toSeq(header.Channels.GroupBy(static channel => Prefix(channel.Name)).OrderBy(static group => group.Key.IsSome)).Map(group => {
            Seq<Channel> channels = toSeq(group).Strict();
            Option<ExrLayout> layout = ExrLayout.Of(channels);
            ExrPlane plane = new(part, Optional(header.Name).Filter(static name => name.Length > 0), group.Key,
                channels.Map(static channel => channel.Name).Strict(), header.IsDeep, ExrHeader.Content(header, layout.Bind(static held => held.Alpha))) {
                DisplayExtent = Sized(header.DisplayWindow.Width, header.DisplayWindow.Height).ToOption(),
                Levels = Levels(header),
                Generation = Some((generation, header.DataWindow, header.DisplayWindow, header.Compression,
                    channels.Map(static channel => (channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear)).Strict())),
            };
            return (plane, channels, layout);
        });

    private static Option<string> Prefix(string name) => name.LastIndexOf('.') is > 0 and var dot ? Some(name[..dot]) : None;

    // --- [GEOMETRY]

    private static Fin<PixelExtent> Sized(long width, long height)
        => Fault.Unless(width <= int.MaxValue && height <= int.MaxValue, ImagingReason.Oversize, (width, height)).Bind(_ => PixelExtent.Validated((int)width, (int)height));

    private static int Levels(Header header)
        => header.Tiles is { LevelMode: not TileLevelMode.OneLevel } tiles
            ? 1 + BitOperations.Log2((ulong)Scaled(tiles.LevelMode is TileLevelMode.MipmapLevels
                    ? long.Max(header.DataWindow.Width, header.DataWindow.Height) : long.Min(header.DataWindow.Width, header.DataWindow.Height),
                tiles.RoundingMode is TileRoundingMode.RoundUp))
            : 1;

    private static long Scaled(long size, bool up) => up ? (long)BitOperations.RoundUpToPowerOf2((ulong)size) : size;

    private static long Reduced(long size, Header header, int level)
        => long.Max(1L, (header.Tiles is { RoundingMode: TileRoundingMode.RoundUp } ? size + (1L << level) - 1L : size) >> level);

    private static Fin<(PixelExtent Extent, Rectangle Window, Point Corner)> Canvas(Header header, int level)
        => level switch {
            0 => from extent in Sized(header.DisplayWindow.Width, header.DisplayWindow.Height)
                 from size in Sized(header.DataWindow.Width, header.DataWindow.Height)
                 select (extent, new Rectangle(int.CreateChecked((long)header.DataWindow.MinX - header.DisplayWindow.MinX),
                         int.CreateChecked((long)header.DataWindow.MinY - header.DisplayWindow.MinY), size.Width, size.Height),
                     new Point(header.DisplayWindow.MinX, header.DisplayWindow.MinY)),
            _ => Sized(Reduced(header.DataWindow.Width, header, level), Reduced(header.DataWindow.Height, header, level))
                .Map(extent => (extent, new Rectangle(0, 0, extent.Width, extent.Height), new Point(header.DataWindow.MinX, header.DataWindow.MinY))),
        };

    // --- [DECODING]

    private IO<PixelFrame> Decoded((int Part, ExrLayout Layout) view, Option<Rectangle> region, int level)
        => Decoded(Seq(view), region, level).Map(static frames => frames[0]);

    private IO<Seq<PixelFrame>> Decoded(Seq<(int Part, ExrLayout Layout)> views, Option<Rectangle> region, int level)
        => views.Map(static (view, order) => (view.Part, view.Layout, Order: order)).AsEnumerable().GroupBy(static view => view.Part)
            .MapM(group => Decoded(group.Key, toSeq(group.Select(static view => view.Layout)).Strict(), region, level)
                .Map(frames => group.Zip(frames, static (view, frame) => (view.Order, Frame: frame))))
            .Map(static groups => toSeq(groups.AsEnumerable().SelectMany(static group => group).OrderBy(static view => view.Order).Select(static view => view.Frame)).Strict());

    private IO<Seq<PixelFrame>> Decoded(int part, Seq<ExrLayout> layouts, Option<Rectangle> region, int level)
        => from canvas in IO.lift(Canvas(Parts[part], level))
           let window = region.Map(asked => Rectangle.Intersect(canvas.Window, asked)).IfNone(canvas.Window)
           from held in IO.lift(Fault.Unless(window is { Width: > 0, Height: > 0 }, ImagingReason.NoSamples, region))
           from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from bounded in IO.lift(Fault.Unless((long)size.Width * size.Height <= PixelExtent.MaximumPixels, ImagingReason.Oversize, (size.Width, size.Height)))
           let wanted = new Box2i(canvas.Corner.X + window.X, canvas.Corner.Y + window.Y, canvas.Corner.X + window.Right - 1, canvas.Corner.Y + window.Bottom - 1)
           from decodings in IO.lift(() => layouts.Map(layout => new Decoding(layout, size)).Strict())
           from converted in decodings.Exists(static decoding => decoding.Layout.LuminanceChroma)
               ? ReadPart(part).Bind(decoded => IO.lift(() => decodings.Filter(static decoding => decoding.Layout.LuminanceChroma)
                   .Iter(decoding => Converted(Parts[part], decoded.GetLevel(level, level), decoding, wanted))))
               : unitIO
           from painted in Painted(part, level, decodings.Filter(static decoding => !decoding.Layout.LuminanceChroma).Strict(), wanted)
           select decodings.Map(decoding => new PixelFrame(window.Location, size, canvas.Extent, ExrHeader.Content(Parts[part], decoding.Layout.Alpha), decoding.Samples,
               decoding.Integers.Map(static integers => (ReadOnlyMemory2D<uint>)integers))).Strict();

    private IO<Unit> Painted(int part, int level, Seq<Decoding> decodings, Box2i wanted) {
        Channel[] channels = [.. Parts[part].Channels];
        int reach = channels.Max(static channel => channel.YSampling) - 1;
        BlockInfo[] blocks = decodings.IsEmpty ? [] : [.. Enumerable.Range(0, _reader.GetNumBlocks(part)).Select(index => _reader.GetBlockInfo(part, index))
            .Where(block => (block.LevelX, block.LevelY) == (level, level)
                && block.Region.MinX <= wanted.MaxX && block.Region.MaxX >= wanted.MinX
                && block.Region.MinY <= wanted.MaxY && (long)block.Region.MaxY + reach >= wanted.MinY)];
        int longest = (int)blocks.Select(static block => block.UncompressedByteCount.GetValueOrDefault()).DefaultIfEmpty().Max();
        Lanes[] sources = [.. channels.Select(channel => new Lanes(channel,
            decodings.Bind(decoding => Placed(decoding, source => source.Exists(held => ReferenceEquals(held, channel)))).Strict(),
            decodings.Filter(decoding => decoding.Layout.Integers.Exists(source => ReferenceEquals(source, channel))).Choose(static decoding => decoding.Integers).Strict()))];
        Seq<(Memory2D<Vector4> Pixels, int Component)> absent = decodings.Bind(static decoding => Placed(decoding, static source => source.IsNone)).Strict();

        return Kernels.Banded(blocks, from reader in _opened from bytes in use(() => MemoryOwner<byte>.Allocate(longest)) select (Reader: reader, Bytes: bytes),
            (held, block) => Succeeded(held.Reader.DecodeBlock(part, block.BlockIndex, held.Bytes.Span)).Map(_ => {
                Paint(block.Region, wanted, held.Bytes.Span, sources, absent);
                return unit;
            }));

        static Seq<(Memory2D<Vector4> Pixels, int Component)> Placed(Decoding decoding, Func<Option<Channel>, bool> chosen)
            => decoding.Layout.Samples.Map(static (source, component) => (Source: source, Component: component)).Filter(lane => chosen(lane.Source))
                .Map(lane => (decoding.Pixels, lane.Component));
    }

    private static void Paint(Box2i block, Box2i wanted, ReadOnlySpan<byte> bytes, Lanes[] sources, Seq<(Memory2D<Vector4> Pixels, int Component)> absent) {
        int left = int.Max(block.MinX, wanted.MinX);
        int width = int.Min(block.MaxX, wanted.MaxX) - left + 1;
        using SpanOwner<float> converted = SpanOwner<float>.Allocate((int)block.Width);
        using SpanOwner<float> spread = SpanOwner<float>.Allocate(width);
        for (int row = 0; row < block.Height; row++) {
            int y = block.MinY + row;
            if (y >= wanted.MinY && y <= wanted.MaxY) {
                foreach ((Memory2D<Vector4> pixels, int component) in absent)
                    Lane(pixels, y, component).Fill(component is 3 ? 1f : 0f);
            }

            foreach (Lanes lanes in sources) {
                Channel channel = lanes.Source;
                if (y % channel.YSampling is not 0) continue;
                ReadOnlySpan<byte> samples = bytes[..((int)block.Width / channel.XSampling * (channel.PixelType is PixelType.Half ? 2 : 4))];
                bytes = bytes[samples.Length..];
                int bottom = int.Min(y + channel.YSampling - 1, wanted.MaxY);
                if (lanes.Pixels.IsEmpty || bottom < wanted.MinY) continue;
                ReadOnlySpan<float> values = Spread(Singles(channel.PixelType, samples, converted.Span), left - block.MinX, channel.XSampling, spread.Span);
                for (int target = int.Max(y, wanted.MinY); target <= bottom; target++) {
                    foreach ((Memory2D<Vector4> pixels, int component) in lanes.Pixels)
                        values.CopyTo(Lane(pixels, target, component));
                }

                if (lanes.Integers.IsEmpty) continue;
                ReadOnlySpan<uint> integers = Spread(MemoryMarshal.Cast<byte, uint>(samples), left - block.MinX, channel.XSampling, MemoryMarshal.Cast<float, uint>(spread.Span));
                for (int target = int.Max(y, wanted.MinY); target <= bottom; target++) {
                    foreach (Memory2D<uint> plane in lanes.Integers)
                        integers.CopyTo(plane.Span.GetRowSpan(target - wanted.MinY)[(left - wanted.MinX)..]);
                }
            }
        }

        RefEnumerable<float> Lane(Memory2D<Vector4> pixels, int y, int component)
            => MemoryMarshal.Cast<Vector4, float>(pixels.Span.GetRowSpan(y - wanted.MinY).Slice(left - wanted.MinX, width)).AsSpan2D(width, 4).GetColumn(component);
    }

    private static ReadOnlySpan<float> Singles(PixelType type, ReadOnlySpan<byte> samples, Span<float> converted) {
        switch (type) {
            case PixelType.Float:
                return MemoryMarshal.Cast<byte, float>(samples);
            case PixelType.UInt:
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, uint>(samples), converted);
                return converted;
            case PixelType.Half:
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, Half>(samples), converted);
                return converted;
            default:
                throw Fault.Of(ImagingReason.Unsupported, type).ToErrorException();
        }
    }

    private static ReadOnlySpan<T> Spread<T>(ReadOnlySpan<T> samples, int first, int step, Span<T> spread) where T : unmanaged {
        if (step is 1) return samples.Slice(first, spread.Length);
        for (int x = 0; x < spread.Length; x++)
            spread[x] = samples[(first + x) / step];
        return spread;
    }

    private static void Converted(Header header, PartLevel level, Decoding decoding, Box2i wanted) {
        Seq<Channel> channels = decoding.Layout.Samples.Somes().Strict();
        InterleavedFloatImage converted = PartConversion.LuminanceChromaToRgbaFloat(new Part(
            new Header(PartType.Scanline, level.Region, channels.Map(static channel =>
                new Channel(ExrPlane.LocalName(channel.Name), channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear)), chromaticities: header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, channels.Map(channel => new ChannelBuffer(ExrPlane.LocalName(channel.Name), channel.PixelType, level.GetChannel(channel.Name).Data)))],
            isComplete: true));
        MemoryMarshal.Cast<float, Vector4>(converted.Data).AsSpan2D((int)level.Height, (int)level.Width)
            .Slice((int)((long)wanted.MinY - level.Region.MinY), (int)((long)wanted.MinX - level.Region.MinX), decoding.Pixels.Height, decoding.Pixels.Width).CopyTo(decoding.Pixels.Span);
    }

    private static Fin<Unit> Succeeded(ReaderResult result)
        => Fault.Unless(result.IsSuccess, ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));
}
