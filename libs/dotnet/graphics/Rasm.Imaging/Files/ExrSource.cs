using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ExrSource {
    private sealed class Decoding(ExrLayout layout, PixelExtent size) {
        internal ExrLayout Layout { get; } = layout;
        internal PixelExtent Size { get; } = size;
        internal Vector4[] Samples { get; } = new Vector4[size.Width * size.Height];
        internal Option<Memory2D<uint>> Integers { get; }
            = layout.Integers.Map(_ => new Memory2D<uint>(new uint[size.Width * size.Height], size.Height, size.Width));

        internal Memory2D<Vector4> Pixels => new(Samples, Size.Height, Size.Width);
    }

    private sealed record Lanes(Channel Source, Seq<(Memory2D<Vector4> Pixels, int Component)> Pixels, Seq<Memory2D<uint>> Integers);

    private readonly record struct Grid(int First, int Across, long Width, long Height);

    private readonly ExrBytes _bytes;
    private readonly string _name;
    private readonly bool _partial;
    private readonly ExrReader _reader;
    private readonly ConcurrentBag<ExrReader> _idle;
    private readonly Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> _groups;

    public Seq<Header> Parts { get; }

    private ExrSource(ExrBytes bytes, string name, bool partial, ExrReader reader, ConcurrentBag<ExrReader> idle) {
        (_bytes, _name, _partial, _reader, _idle) = (bytes, name, partial, reader, idle);
        Parts = toSeq(Enumerable.Range(0, reader.NumParts)).Map(reader.GetHeader).Strict();
        _groups = Parts.Map(static (header, index) => (Header: header, Index: index)).Bind(static part => Groups(part.Header, part.Index)).Strict();
    }

    internal static IO<ExrSource> Opened(ImageBytes bytes, string name, bool partial)
        => from held in IO.lift(() => ExrBytes.Opened(bytes))
           from idle in use(static () => new ConcurrentBag<ExrReader>(), static readers => IO.lift(() => toSeq(readers).Iter(static reader => reader.Dispose())))
           from reader in IO.lift(() => held.Reader().Map(opened => {
               idle.Add(opened);
               return opened;
           }))
           select new ExrSource(held, name, partial, reader, idle);

    public Seq<ExrPlane> Planes => _groups.Map(static group => group.Plane);
    public Seq<string> Layers => Planes.Bind(static plane => plane.PartName.ToSeq() + plane.Layer.ToSeq()).Distinct().Strict();
    public FileMetadata Metadata => ExrHeader.Metadata(Parts[0]);

    internal OpenedImage Image => new(Metadata, IO.pure(Layers), reading => IO.lift(Named(reading.Layer).Bind(view => Streamed(view, 0, reading.Partial))
        .Map(stream => reading.Values ? stream.As(new PixelContent.Values()) : stream)));

    // --- [READING]

    public IO<Part> ReadPart(int part)
        => IO.liftVAsync(environment => _reader.ReadPartAsync(part, environment.Token))
            .Bind(static result => IO.lift(ExrBytes.Succeeded(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status)))));

    public IO<PixelFrame> Read(Option<string> name = default, Option<Rectangle> region = default)
        => IO.lift(Named(name).Bind(view => Streamed(view, 0, _partial))).Bind(stream => stream.Cut(region));

    public IO<PixelFrame> Read(ExrPlane plane, Option<string> channel = default, Option<Rectangle> region = default, int level = 0)
        => IO.lift(Stream(plane, channel, level)).Bind(stream => stream.Cut(region));

    public IO<Seq<PixelFrame>> Read(Seq<(ExrPlane Plane, ExrChannels Layout)> selection, Option<Rectangle> region = default, int level = 0)
        => IO.lift(selection.Traverse(request =>
            from resolved in Resolved(request.Plane, level)
            from layout in ExrLayout.Exact(request.Layout, resolved.Channels)
            from view in Flat(resolved.Plane, layout)
            select view).As()).Bind(views => Decoded(views, region, level, _partial));

    public Fin<PixelReader> Stream(ExrPlane plane, Option<string> channel = default, int level = 0)
        => Resolved(plane, level).Bind(resolved => Flat(resolved.Plane, channel.Match(
            Some: name => resolved.Channels.Find(held => string.Equals(held.Name, name, StringComparison.Ordinal)).Map(ExrLayout.Scalar),
            None: () => Whole(resolved.Channels, resolved.Layout)))).Bind(view => Streamed(view, level, _partial));

    [Description("Byte at which each row of each channel of a plane starts, for a caller that maps the file. None unless its part holds every row as plain 32-bit floats")]
    public Option<Seq<ImmutableArray<long>>> Rows(ExrPlane plane)
        => from resolved in Resolved(plane, 0).ToOption()
           let header = Parts[plane.Part]
           let row = sizeof(float) * header.DataWindow.Width
           let width = row * header.Channels.Count
           from plain in Some(header).Filter(static held => held is { Compression: TinyEXR.Compression.None, IsTiled: false, IsDeep: false }
               && held.Channels.All(static channel => channel is { PixelType: PixelType.Float, XSampling: 1, YSampling: 1 }))
           let blocks = Blocks(plane.Part, 0, plain.DataWindow, reach: 0).ToArray()
           from whole in Some(_bytes.Length).Filter(length => System.Array.TrueForAll(blocks, block => !block.IsMissing && block.FileOffset + block.ChunkHeaderByteCount + (block.Region.Height * width) <= length))
           select plane.Channels.Map(name => {
               long lane = row * plain.Channels.TakeWhile(channel => !string.Equals(channel.Name, name, StringComparison.Ordinal)).Count();
               return (ImmutableArray<long>)[.. blocks.SelectMany(block => Enumerable.Range(0, (int)block.Region.Height).Select(at => block.FileOffset + block.ChunkHeaderByteCount + (at * width) + lane))];
           }).Strict();

    private Fin<PixelReader> Streamed((int Part, ExrLayout Layout) view, int level, bool partial)
        => Canvas(Parts[view.Part], level).Map(canvas => new PixelReader(canvas.Extent, canvas.Window, ExrHeader.Content(Parts[view.Part], view.Layout.Alpha),
            region => Decoded(Seq(view), region, level, partial).Map(static frames => frames[0])) { Integers = view.Layout.Integers.IsSome });

    // --- [SELECTION]

    private static Option<ExrLayout> Whole(Seq<Channel> channels, Option<ExrLayout> layout) => layout | channels.Head.Map(ExrLayout.Scalar);

    private static Fin<(int Part, ExrLayout Layout)> Flat(ExrPlane plane, Option<ExrLayout> layout)
        => plane.Deep ? Fault.Of(ImagingReason.Unsupported, plane.Name)
            : layout.ToFin(Fault.Of(ImagingReason.NoSamples, plane)).Map(held => (plane.Part, held));

    private Fin<(int Part, ExrLayout Layout)> Named(Option<string> name)
        => toSeq(_groups.Where(group => name.ForAll(layer => group.Plane.Name == Some(layer) || group.Plane.PartName == Some(layer)))
                .OrderBy(static group => group.Plane.Deep)
                .ThenBy(group => name.Exists(layer => group.Plane.Layer != Some(layer)))
                .ThenByDescending(static group => group.Layout.IsSome))
            .Head.ToFin(Fault.Of(ImagingReason.NoSamples, name))
            .Bind(static group => Flat(group.Plane, Whole(group.Channels, group.Layout)));

    private Fin<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Resolved(ExrPlane plane, int level)
        => from held in _groups.Find(read => read.Plane.Part == plane.Part && read.Plane.Layer == plane.Layer).ToFin(Fault.Of(ImagingReason.NoSamples, plane))
           from matched in Fault.Unless(held.Plane.PartName == plane.PartName && held.Plane.Channels == plane.Channels
               && plane.DisplayExtent.ForAll(extent => held.Plane.DisplayExtent == Some(extent))
               && plane.Generation.ForAll(generation => held.Plane.Generation == Some(generation) && held.Plane.Content == plane.Content),
               ImagingReason.Mismatch, plane)
           from reached in Fault.Unless(level >= 0 && level < held.Plane.Levels, ImagingReason.Range, level)
           select held;

    private static Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Groups(Header header, int part)
        => toSeq(header.Channels.GroupBy(static channel => Prefix(channel.Name)).OrderBy(static group => group.Key.IsSome)).Map(group => {
            Seq<Channel> channels = toSeq(group).Strict();
            Option<ExrLayout> layout = ExrLayout.Of(channels);
            ExrPlane plane = new(part, Optional(header.Name).Filter(static name => name.Length > 0), group.Key,
                channels.Map(static channel => channel.Name).Strict(), header.IsDeep, ExrHeader.Content(header, layout.Bind(static held => held.Alpha))) {
                DisplayExtent = Sized(header.DisplayWindow.Width, header.DisplayWindow.Height).ToOption(),
                Levels = Levels(header),
                Generation = Some((header.DataWindow, header.DisplayWindow, header.Compression,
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

    private IO<Seq<PixelFrame>> Decoded(Seq<(int Part, ExrLayout Layout)> views, Option<Rectangle> region, int level, bool partial)
        => views.Map(static (view, order) => (view.Part, view.Layout, Order: order)).AsEnumerable().GroupBy(static view => view.Part)
            .MapM(group => Decoded(group.Key, toSeq(group.Select(static view => view.Layout)).Strict(), region, level, partial)
                .Map(frames => group.Zip(frames, static (view, frame) => (view.Order, Frame: frame))))
            .Map(static groups => toSeq(groups.AsEnumerable().SelectMany(static group => group).OrderBy(static view => view.Order).Select(static view => view.Frame)).Strict());

    private IO<Seq<PixelFrame>> Decoded(int part, Seq<ExrLayout> layouts, Option<Rectangle> region, int level, bool partial)
        => from canvas in IO.lift(Canvas(Parts[part], level))
           let window = region.Map(asked => Rectangle.Intersect(canvas.Window, asked)).IfNone(canvas.Window)
           from held in IO.lift(Fault.Unless(window is { Width: > 0, Height: > 0 }, ImagingReason.NoSamples, region))
           let read = layouts.Exists(static layout => layout.LuminanceChroma) ? Rectangle.Intersect(canvas.Window, Sampled(Parts[part], canvas.Window, window)) : window
           from size in IO.lift(PixelExtent.Validated(read.Width, read.Height))
           from bounded in IO.lift(Fault.Unless((long)size.Width * size.Height <= PixelExtent.MaximumPixels, ImagingReason.Oversize, (size.Width, size.Height)))
           let wanted = new Box2i(canvas.Corner.X + read.X, canvas.Corner.Y + read.Y, canvas.Corner.X + read.Right - 1, canvas.Corner.Y + read.Bottom - 1)
           from decodings in IO.lift(() => layouts.Map(layout => new Decoding(layout, size)).Strict())
           from damage in Painted(part, level, decodings, wanted, canvas.Corner, partial)
           from converted in IO.lift(() => decodings.Filter(static decoding => decoding.Layout.LuminanceChroma).Iter(decoding => Converted(Parts[part], decoding, wanted)))
           from frames in IO.lift(decodings.Traverse(decoding => new PixelFrame(read.Location, size, canvas.Extent, ExrHeader.Content(Parts[part], decoding.Layout.Alpha), decoding.Samples,
               decoding.Integers.Map(static integers => (ReadOnlyMemory2D<uint>)integers)) { Damage = damage }.Cut(window)).As())
           select frames.Strict();

    [Description("A region widened to the samples its first and last pixels lie between, where channels hold fewer than one a pixel")]
    private static Rectangle Sampled(Header header, Rectangle window, Rectangle region) {
        (int across, int down) = (header.Channels.Max(static channel => channel.XSampling), header.Channels.Max(static channel => channel.YSampling));
        return Rectangle.FromLTRB(region.Left - ((region.Left - window.Left) % across), region.Top - ((region.Top - window.Top) % down), region.Right + across, region.Bottom + down);
    }

    private IO<Seq<PixelDamage>> Painted(int part, int level, Seq<Decoding> decodings, Box2i wanted, Point corner, bool partial) {
        Channel[] channels = [.. Parts[part].Channels];
        int reach = channels.Max(static channel => channel.YSampling) - 1;
        BlockInfo[] blocks = [.. Blocks(part, level, wanted, reach)];
        int longest = (int)blocks.Max(static block => block.UncompressedByteCount.GetValueOrDefault());
        ConcurrentBag<PixelDamage> damage = [];
        Lanes[] sources = [.. channels.Select(channel => new Lanes(channel,
            decodings.Bind(decoding => Filled(decoding, source => source.Exists(held => ReferenceEquals(held, channel)))).Strict(),
            decodings.Filter(decoding => decoding.Layout.Integers.Exists(source => ReferenceEquals(source, channel))).Choose(static decoding => decoding.Integers).Strict()))];
        Seq<(Memory2D<Vector4> Pixels, int Component)> absent = decodings.Bind(static decoding => Filled(decoding, static source => source.IsNone)).Strict();

        return Kernels.Banded(blocks,
                from reader in use(() => _idle.TryTake(out ExrReader? held) ? held : _bytes.Reader().ThrowIfFail(), held => IO.lift(() => _idle.Add(held)))
                from bytes in use(() => MemoryOwner<byte>.Allocate(longest))
                select (Reader: reader, Bytes: bytes),
                (held, block) => _bytes.Decode(held.Reader, block, channel => sources.Any(lanes => ReferenceEquals(lanes.Source, channel) && !lanes.Pixels.IsEmpty), held.Bytes.Memory).Match(
                    Succ: Fin<Unit> (_) => {
                        Paint(block.Region, wanted, held.Bytes.Span, sources, absent);
                        return unit;
                    },
                    Fail: Fin<Unit> (error) => {
                        Rectangle area = Rectangle.Intersect(Placed(wanted, 0), Placed(block.Region, reach));
                        if (!partial) return Fault.Of(ImagingReason.Damaged, (_name, area), inner: error);
                        damage.Add(new PixelDamage(area, error));
                        return unit;
                    }))
            .Map(_ => toSeq(damage.OrderBy(static held => (held.Area.Y, held.Area.X))).Strict());

        Rectangle Placed(Box2i box, int below) => new(box.MinX - corner.X, box.MinY - corner.Y, (int)box.Width, (int)box.Height + below);

        static Seq<(Memory2D<Vector4> Pixels, int Component)> Filled(Decoding decoding, Func<Option<Channel>, bool> chosen)
            => decoding.Layout.Samples.Map(static (source, component) => (Source: source, Component: component)).Filter(lane => chosen(lane.Source))
                .Map(lane => (decoding.Pixels, lane.Component));
    }

    [Description("The blocks a region needs, by where they stand, as a file can hold a million of them. A row of fewer samples also fills the reach of rows after it")]
    private IEnumerable<BlockInfo> Blocks(int part, int level, Box2i wanted, int reach) {
        Box2i data = Parts[part].DataWindow;
        Grid grid = Laid(part, level);
        (long left, long right) = ((wanted.MinX - (long)data.MinX) / grid.Width, (wanted.MaxX - (long)data.MinX) / grid.Width);
        (long top, long bottom) = (long.Max(0L, wanted.MinY - (long)data.MinY - reach) / grid.Height, (wanted.MaxY - (long)data.MinY) / grid.Height);
        return Enumerable.Sequence(top, bottom, 1L).SelectMany(_ => Enumerable.Sequence(left, right, 1L), (row, column) => _reader.GetBlockInfo(part, checked((int)(grid.First + (row * grid.Across) + column))));
    }

    private Grid Laid(int part, int level) {
        Header header = Parts[part];
        if (header.Tiles is not { } tiles) return new(0, 1, header.DataWindow.Width, _reader.GetBlockInfo(part, 0).Region.Height);

        for (int first = 0; ;) {
            BlockInfo block = _reader.GetBlockInfo(part, first);
            int across = Tiled(header.DataWindow.Width, block.LevelX, tiles.TileSizeX);
            if ((block.LevelX, block.LevelY) == (level, level)) return new(first, across, tiles.TileSizeX, tiles.TileSizeY);
            first += across * Tiled(header.DataWindow.Height, block.LevelY, tiles.TileSizeY);
        }

        int Tiled(long size, int at, uint edge) => (int)((Reduced(size, header, at) + edge - 1L) / edge);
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

    private static void Converted(Header header, Decoding decoding, Box2i read) {
        Seq<(Channel Source, int Component)> channels = decoding.Layout.Samples.Map(static (source, component) => source.Map(held => (held, component))).Somes().Strict();
        Part stored = new(
            new Header(PartType.Scanline, read, channels.Map(static channel => new Channel(ExrPlane.LocalName(channel.Source.Name), PixelType.Float, channel.Source.XSampling, channel.Source.YSampling)),
                chromaticities: header.Chromaticities),
            [new FlatLevel(0, 0, read, channels.Map(channel => new ChannelBuffer(ExrPlane.LocalName(channel.Source.Name), PixelType.Float, MemoryMarshal.AsBytes<float>(Picked(channel.Source, channel.Component)))))],
            isComplete: true);
        MemoryMarshal.Cast<float, Vector4>(PartConversion.LuminanceChromaToRgbaFloat(stored).Data).CopyTo(decoding.Samples);

        float[] Picked(Channel channel, int component) {
            (int across, int down) = (1 + ((decoding.Size.Width - 1) / channel.XSampling), 1 + ((decoding.Size.Height - 1) / channel.YSampling));
            float[] picked = GC.AllocateUninitializedArray<float>(across * down);
            for (int at = 0; at < picked.Length; at++)
                picked[at] = decoding.Samples[(at / across * channel.YSampling * decoding.Size.Width) + (at % across * channel.XSampling)][component];
            return picked;
        }
    }
}
