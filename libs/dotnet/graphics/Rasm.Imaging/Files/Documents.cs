using System.Buffers.Binary;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DocumentLayer {
    public sealed record Raster(string Name, PixelReader Pixels, BlendingMode Mode, float Opacity, bool Visible) : DocumentLayer(Name, Opacity, Visible);

    public sealed record Folder(string Name, Option<BlendingMode> Mode, float Opacity, bool Visible, bool Open, Seq<DocumentLayer> Children) : DocumentLayer(Name, Opacity, Visible);

    public string Name { get; }
    public float Opacity { get; }
    public bool Visible { get; }

    [Description("Share of its own colors that shows, which leaves the layers that show inside it as they are")]
    public float Fill { get; init; } = 1f;

    [Description("How far each part of the layer shows, as alpha. Over a folder it covers all that stands in it")]
    public Option<PixelReader> Mask { get; init; }

    [Description("Shows inside the layer under it alone")]
    public bool Clipped { get; init; }

    private DocumentLayer(string name, float opacity, bool visible) => (Name, Opacity, Visible) = (name, opacity, visible);

    [Description("The pictures of this layer from the bottom up, each under the names of the folders it stands in and its own")]
    public Seq<(Seq<string> Path, Raster Layer)> Rasters()
        => this switch {
            Raster raster => Seq((Seq(Name), raster)),
            Folder folder => folder.Children.Bind(static child => child.Rasters()).Map(row => (Name.Cons(row.Path), row.Layer)),
        };

    internal Seq<string> Names() => this is Folder folder ? folder.Children.Bind(static child => child.Names()).Add(Name) : Seq(Name);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Documents {
    private const int MaximumRecords = 8000;
    private const short MaskChannel = -2;
    private const short JoinedMaskChannel = -3;
    private const int MaskFields = 4 * sizeof(int) + 2 * sizeof(byte);
    private static readonly uint s_signature = BinaryPrimitives.ReadUInt32BigEndian("8BIM"u8);
    private static readonly uint s_unicode = BinaryPrimitives.ReadUInt32BigEndian("luni"u8);
    private static readonly uint s_section = BinaryPrimitives.ReadUInt32BigEndian("lsct"u8);
    private static readonly uint s_nestedSection = BinaryPrimitives.ReadUInt32BigEndian("lsdk"u8);
    private static readonly uint s_fill = BinaryPrimitives.ReadUInt32BigEndian("iOpa"u8);
    private static readonly uint s_pass = BinaryPrimitives.ReadUInt32BigEndian("pass"u8);
    private static readonly FrozenDictionary<uint, BlendingMode> s_modes = BlendingMode.Items.ToFrozenDictionary(static mode => mode.BlendModeKey);
    private static readonly Encoding s_macRoman = CodePagesEncodingProvider.Instance.GetEncoding(10000) ?? throw new UnreachableException("Mac Roman missing from CodePagesEncodingProvider");
    internal static FrozenDictionary<OutputDepth, (uint Layers, uint Transparency)> Keys { get; } = new Dictionary<OutputDepth, (uint Layers, uint Transparency)> {
        [OutputDepth.UInt8] = (BinaryPrimitives.ReadUInt32BigEndian("Layr"u8), BinaryPrimitives.ReadUInt32BigEndian("MTrn"u8)),
        [OutputDepth.UInt16] = (BinaryPrimitives.ReadUInt32BigEndian("Lr16"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt16"u8)),
        [OutputDepth.Float32] = (BinaryPrimitives.ReadUInt32BigEndian("Lr32"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt32"u8)),
    }.ToFrozenDictionary();
    internal static TiffFieldInfo SourceField { get; } = new((TiffTag)(ushort)ExifTag.ImageSourceData, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2,
        TiffType.UNDEFINED, FieldBit.Custom, okToChange: true, passCount: true, nameof(ExifTag.ImageSourceData));
    private static readonly Seq<(short Id, int Component)> s_colorChannels = [(-1, 3), (0, 0), (1, 1), (2, 2)];

    private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

    // --- [READING]

    [Description("Layers Photoshop keeps in a TIFF, each decoded at the first read of its pixels")]
    internal static IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>> Layers(ImageBytes bytes, string path)
        => (from stream in use(() => PictureFile.Reader(bytes))
            from tiff in TiffFiles.Opened(stream, path, "r")
            from directory in IO.lift(() => tiff.GetField(SourceField.Tag) is [_, var block] ? LayerData.Directory(block.GetBytes()) : Option<LayerDirectory>.None)
            from canvas in IO.lift(TiffFiles.Extent(tiff))
            from layers in IO.lift(directory.Traverse(held => held.Layered(canvas, TiffFiles.EncodingOf(tiff)).Map(layers => (held.Depth, Layers: layers))).As())
            select layers).Bracket();

    [Description("The mode a layer blends by, none for a folder whose layers blend with what lies under it")]
    internal static Fin<Option<BlendingMode>> Blend(string name, uint key)
        => key == s_pass ? Option<BlendingMode>.None : s_modes.TryGetValue(key, out BlendingMode? mode) ? Some(mode) : Fault.Of(ImagingReason.Unsupported, (name, key));

    [Description("A mask as far as it was painted, and over the whole canvas where the layer shows past that. Its density is the share of the layer it can hide")]
    internal static PixelReader Masking(PixelReader painted, Rectangle area, float outside, float density) {
        float shown = Covered(outside);
        PixelExtent canvas = painted.Extent;
        return shown is 0f ? painted : PixelReader.Whole(canvas, new Rectangle(0, 0, canvas.Width, canvas.Height), painted.Content, painted.Read(painted.Window)
            .Map(frame => Spread(density is 1f ? frame : frame.Map(painted.Content, pixel => pixel with { W = Covered(pixel.W) }))));

        float Covered(float held) => 1f - density * (1f - held);

        PixelFrame Spread(PixelFrame frame) {
            (PixelFrame whole, Memory2D<Vector4> pixels) = PixelFrame.Blank(Point.Empty, canvas, canvas, painted.Content);
            pixels.Span.Fill(new Vector4(Vector3.Zero, shown));
            if (Rectangle.Intersect(area, whole.Window) is { Width: > 0, Height: > 0 } held)
                frame.View.Span.Slice(held.Y - area.Y, held.X - area.X, held.Height, held.Width).CopyTo(pixels.Span.Slice(held.Y, held.X, held.Height, held.Width));
            return whole;
        }
    }

    private sealed record LayerDirectory(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data) {
        [Description("The records as a tree. A folder closes after what it holds, behind a record that opened it")]
        public Fin<Seq<DocumentLayer>> Layered(PixelExtent canvas, Option<ColorEncoding> encoding) {
            LayerData data = Data.FromStart();
            return Layers.FoldM(Seq(Seq<DocumentLayer>()), (groups, layer) => data.Channels(layer.Channels, layer.Name).Bind(channels =>
                (layer.Section, groups) switch {
                    (3, _) => Seq<DocumentLayer>().Cons(groups),
                    (1 or 2, [var children, var parent, ..]) => Gathered(layer, channels, canvas, children).Map(folder => parent.Add(folder).Cons(groups.Skip(2))),
                    (0, [var siblings, ..]) => Painted(layer, channels, canvas, encoding).Map(raster => siblings.Add(raster).Cons(groups.Skip(1))),
                    _ => Fault.Of(ImagingReason.Malformed, (layer.Section, layer.Name)),
                })).As().Bind(static Fin<Seq<DocumentLayer>> (groups) => groups is [var root] ? root : Fault.Of(ImagingReason.Malformed, groups.Count));
        }

        private Fin<DocumentLayer> Gathered(LayerHeader layer, Map<short, LayerData> channels, PixelExtent canvas, Seq<DocumentLayer> children)
            => from mask in Masked(layer, channels, canvas)
               from mode in Blend(layer.Name, layer.Mode)
               select (DocumentLayer)new DocumentLayer.Folder(layer.Name, mode, layer.Opacity, layer.Visible, layer.Section is 1, children) { Fill = layer.Fill, Mask = mask, Clipped = layer.Clipped };

        private Fin<DocumentLayer> Painted(LayerHeader layer, Map<short, LayerData> channels, PixelExtent canvas, Option<ColorEncoding> encoding)
            => from mask in Masked(layer, channels, canvas)
               from mode in Blend(layer.Name, layer.Mode).Bind(held => held.ToFin(Fault.Of(ImagingReason.Unsupported, layer.Mode)))
               select (DocumentLayer)new DocumentLayer.Raster(
                   layer.Name, Plane(layer.Window, new PixelContent.Colors(AlphaConvention.Straight, encoding), s_colorChannels, channels, canvas), mode, layer.Opacity, layer.Visible) {
                   Fill = layer.Fill, Mask = mask, Clipped = layer.Clipped,
               };

        private Fin<Option<PixelReader>> Masked(LayerHeader layer, Map<short, LayerData> channels, PixelExtent canvas)
            => Fault.Unless(layer.Mask.IsSome == channels.ContainsKey(MaskChannel), ImagingReason.Malformed, (layer.Name, MaskChannel)).Map(_ => layer.Mask.Filter(static mask => !mask.Disabled)
                .Map(mask => Masking(Plane(mask.Window, new PixelContent.Values(), [(MaskChannel, 3)], channels, canvas), mask.Window, mask.Outside, mask.Density)));

        private PixelReader Plane(Rectangle bounds, PixelContent content, Seq<(short Id, int Component)> lanes, Map<short, LayerData> channels, PixelExtent canvas)
            => PixelReader.Whole(canvas, bounds with { Width = int.Max(1, bounds.Width), Height = int.Max(1, bounds.Height) }, content,
                IO.lift(Fin<PixelFrame> (environment) => Fault.Unless(content is PixelContent.Values || content.Encoding.IsSome, ImagingReason.Unsupported, TiffTag.ICCPROFILE)
                    .Bind(_ => ReadPixels(bounds, content, lanes, channels, Depth, canvas, environment.Token))));
    }

    private sealed class LayerData(ReadOnlyMemory<byte> source, bool littleEndian) {
        private ReadOnlyMemory<byte> _remaining = source;

        public LayerData FromStart() => new(_remaining, littleEndian);

        public static Fin<Option<LayerDirectory>> Directory(ReadOnlyMemory<byte> bytes)
            => from _ in Fault.Unless(bytes.Span.StartsWith(DataBlock), ImagingReason.Malformed, SourceField.Tag)
               let source = bytes[DataBlock.Length..]
               from blocks in new LayerData(source, source.Span.StartsWith("MIB8"u8)).Blocks(4)
               from directory in blocks.Choose(static block => toSeq(Keys).Find(pair => pair.Value.Layers == block.Key)
                   .Map(pair => (Depth: pair.Key, block.Data))).Head.Traverse(static held =>
                   from rawCount in held.Data.Word<short>()
                   let count = int.Abs(rawCount)
                   from bounded in Fault.Unless(count <= MaximumRecords, ImagingReason.Malformed, count)
                   from layers in toSeq(Range(0, count)).TraverseM(_ => held.Data.Header()).As()
                   select new LayerDirectory(held.Depth, layers, held.Data)).As()
               select directory;

        private Fin<LayerData> Slice(int length) => Take(length).Map(bytes => new LayerData(bytes, littleEndian));

        private Fin<ReadOnlyMemory<byte>> Take(int length) {
            if (length < 0 || length > _remaining.Length) return Fault.Of(ImagingReason.Malformed, (length, _remaining.Length));

            ReadOnlyMemory<byte> held = _remaining[..length];
            _remaining = _remaining[length..];
            return held;
        }

        private Fin<T> Word<T>() where T : unmanaged, IBinaryInteger<T>
            => Take(Unsafe.SizeOf<T>()).Map(bytes => littleEndian
                ? T.ReadLittleEndian(bytes.Span, !T.IsNegative(T.AllBitsSet))
                : T.ReadBigEndian(bytes.Span, !T.IsNegative(T.AllBitsSet)));

        private Fin<uint> Key() => Word<uint>().Bind(signature => signature == s_signature ? Word<uint>() : Fault.Of(ImagingReason.Malformed, signature));

        private Fin<Seq<(uint Key, LayerData Data)>> Blocks(int alignment)
            => toSeq(LanguageExt.List.unfold(Some(unit), more => {
                if (more.IsNone || _remaining.IsEmpty) return Option<(Fin<(uint Key, LayerData Data)>, Option<Unit>)>.None;

                Fin<(uint Key, LayerData Data)> block =
                    from key in Key()
                    from length in Word<int>()
                    from data in Slice(length)
                    from _ in Take(unchecked(-length) & (alignment - 1))
                    select (key, data);
                return Some((block, block.ToOption().Map(static _ => unit)));
            })).Traverse(static block => block).As();

        private Fin<Rectangle> Window()
            => from top in Word<int>()
               from left in Word<int>()
               from bottom in Word<int>()
               from right in Word<int>()
               from valid in Fault.Unless(right >= left && bottom >= top && (long)right - left <= int.MaxValue && (long)bottom - top <= int.MaxValue,
                   ImagingReason.Malformed, (left, top, right, bottom))
               select new Rectangle(left, top, right - left, bottom - top);

        [Description("Fields of a mask. Its density stands behind the fields of the mask Photoshop joined with an outline, where the layer has a channel for that one")]
        private Fin<LayerMask> Mask(bool joined)
            => from window in Window()
               from outside in Word<byte>()
               from flags in Word<byte>()
               from _ in Take(joined && _remaining.Length >= MaskFields ? MaskFields : 0)
               from stated in (flags & 16) is 0 ? 0 : Word<byte>()
               from density in (stated & 1) is 0 ? byte.MaxValue : Word<byte>()
               select new LayerMask(window, outside / (float)byte.MaxValue, density / (float)byte.MaxValue, (flags & 2) is not 0);

        private Fin<LayerHeader> Header()
            => from window in Window()
               from channelCount in Word<ushort>()
               from channels in toSeq(Range(0, channelCount)).TraverseM(_ =>
                   from id in Word<short>()
                   from length in Word<int>()
                   select (Id: id, Length: length)).As()
               from mode in Key()
               from flags in Take(4)
               from extraLength in Word<int>()
               from extra in Slice(extraLength)
               from maskLength in extra.Word<int>()
               from mask in extra.Slice(maskLength)
               from coverage in mask._remaining.IsEmpty ? Option<LayerMask>.None : mask.Mask(channels.Exists(static channel => channel.Id is JoinedMaskChannel)).Map(Some)
               from rangesLength in extra.Word<int>()
               from _ in extra.Take(rangesLength)
               from pascalLength in extra.Word<byte>()
               from legacyBytes in extra.Take(pascalLength)
               from padded in extra.Take(~pascalLength & 3)
               from blocks in extra.Blocks(2)
               from name in blocks.Filter(static block => block.Key == s_unicode).Last
                   .Match(Some: static block => block.Data.Name(), None: Fin<string> () => s_macRoman.GetString(legacyBytes.Span))
               from section in blocks.Filter(static block => block.Key == s_section || block.Key == s_nestedSection).Last
                   .Match(Some: block => block.Data.Section(mode), None: Fin<(uint Kind, uint Blend)> () => (0u, mode))
               from fill in blocks.Filter(static block => block.Key == s_fill).Last
                   .Match(Some: static block => block.Data.Word<byte>(), None: static Fin<byte> () => byte.MaxValue)
               select new LayerHeader(name, section.Kind, section.Blend, flags.Span[0] / (float)byte.MaxValue, fill / (float)byte.MaxValue,
                   (flags.Span[2] & 2) is 0, flags.Span[1] is not 0, window, coverage, channels);

        private Fin<string> Name()
            => from chars in Word<int>()
               from valid in Fault.Unless(chars >= 0 && chars <= _remaining.Length / sizeof(char), ImagingReason.Malformed, chars)
               from bytes in Take(chars * sizeof(char))
               select (littleEndian ? Encoding.Unicode : Encoding.BigEndianUnicode).GetString(bytes.Span).TrimEnd('\0');

        private Fin<(uint Kind, uint Blend)> Section(uint mode)
            => from kind in Word<uint>()
               from blend in _remaining.Length >= 2 * sizeof(uint) ? Key() : mode
               select (Kind: kind, Blend: blend);

        public Fin<Map<short, LayerData>> Channels(Seq<(short Id, int Length)> channels, string name)
            => channels.FoldM((Offset: 0, Planes: Map<short, LayerData>()), (held, channel) =>
                from complete in Fault.Unless(channel.Length >= sizeof(ushort) && channel.Length <= _remaining.Length - held.Offset,
                    ImagingReason.Malformed, (name, channel.Id, channel.Length, Available: _remaining.Length - held.Offset))
                from unique in Fault.Unless(!held.Planes.ContainsKey(channel.Id), ImagingReason.Repeated, (name, channel.Id))
                let plane = new LayerData(_remaining.Slice(held.Offset, channel.Length), littleEndian)
                select (Offset: held.Offset + channel.Length, Planes: held.Planes.Add(channel.Id, plane))).As().Map(held => {
                    _remaining = _remaining[held.Offset..];
                    return held.Planes;
                });

        public Fin<Unit> CopyTo(OutputDepth depth, int component, PixelExtent size, Vector4[] pixels, CancellationToken token)
            => from compression in Word<ushort>()
               from supported in Fault.Unless(compression <= 3, ImagingReason.Unsupported, compression)
               from runs in Slice(compression is 1 ? checked(size.Height * sizeof(ushort)) : 0)
               from decoded in Decode(compression, runs, depth, component, size, pixels, token)
               select decoded;

        private Fin<Unit> Decode(ushort compression, LayerData runs, OutputDepth depth, int component, PixelExtent size, Vector4[] pixels, CancellationToken token) {
            int length = checked(size.Width * depth.SampleBytes);
            using MemoryOwner<byte> row = MemoryOwner<byte>.Allocate(length);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(size.Width);
            using MemoryOwner<byte> planes = MemoryOwner<byte>.Allocate(compression is 3 && depth == OutputDepth.Float32 ? length : 0);
            using Stream data = compression switch {
                0 => _remaining.AsStream(),
                1 => Stream.Null,
                _ => new ZLibStream(_remaining.AsStream(), CompressionMode.Decompress),
            };
            Func<Fin<Unit>> read = compression switch {
                1 => () => runs.Word<ushort>().Bind(span => Slice(span)).Bind(packed => packed.Unpack(row.Span)),
                3 when depth == OutputDepth.Float32 => () => Filled(data, planes.Memory).Map(_ => {
                    Accumulate<byte>(planes.Span);
                    return Range(0, sizeof(float)).Iter(lane => planes.Span.Slice(lane * size.Width, size.Width)
                        .CopyTo(row.Span.AsSpan2D(size.Width, sizeof(float)).GetColumn(lane)));
                }),
                _ => () => Filled(data, row.Memory),
            };
            Action decode = depth.Bits switch {
                8 => () => Integers<byte>(byte.MaxValue),
                16 => () => Integers<ushort>(ushort.MaxValue),
                _ => () => MemoryMarshal.Cast<byte, float>(row.Span).CopyTo(samples.Span),
            };
            return Enumerable.Range(0, size.Height).Select(y =>
                    token.IsCancellationRequested
                        ? Errors.Cancelled
                        : read().Map(_ => {
                            depth.ToBigEndian(row.Span);
                            decode();
                            samples.Span.CopyTo(MemoryMarshal.Cast<Vector4, float>(pixels.AsSpan(y * size.Width, size.Width)).AsSpan2D(size.Width, 4).GetColumn(component));
                            return unit;
                        }))
                .FirstOrDefault(static result => result.IsFail, unit)
                .Bind(_ => compression is 1
                    ? Fault.Unless(_remaining.IsEmpty, ImagingReason.Malformed, _remaining.Length)
                    : Try.lift(() => data.ReadByte()).Run().MapFail(static error => Fault.Of(ImagingReason.Malformed, SourceField.Tag, inner: error))
                        .Bind(next => Fault.Unless(next is -1, ImagingReason.Malformed, next)));

            void Integers<T>(float maximum) where T : unmanaged, IBinaryInteger<T> {
                Accumulate<T>(compression is 3 ? row.Span : []);
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(row.Span), samples.Span);
                TensorPrimitives.Divide(samples.Span, maximum, samples.Span);
            }
        }

        private static Fin<Unit> Filled(Stream data, Memory<byte> destination)
            => Try.lift(() => {
                data.ReadExactly(destination.Span);
                return unit;
            }).Run().MapFail(static error => Fault.Of(ImagingReason.Malformed, SourceField.Tag, inner: error));

        private static void Accumulate<T>(Span<byte> bytes) where T : unmanaged, IBinaryInteger<T> {
            Span<T> row = MemoryMarshal.Cast<byte, T>(bytes);
            unchecked {
                for (int at = 1; at < row.Length; at++) row[at] += row[at - 1];
            }
        }

        private Fin<Unit> Unpack(Span<byte> row) {
            ReadOnlySpan<byte> packed = _remaining.Span;
            int read = 0;
            int at = 0;
            while (read < packed.Length) {
                sbyte run = unchecked((sbyte)packed[read++]);
                int count = run >= 0 ? run + 1 : run > sbyte.MinValue ? 1 - run : 0;
                int taken = run >= 0 ? count : run > sbyte.MinValue ? 1 : 0;
                if (taken > packed.Length - read || count > row.Length - at) return Fault.Of(ImagingReason.Malformed, (count, at, row.Length));

                packed.Slice(read, run >= 0 ? count : 0).CopyTo(row.Slice(at, count));
                row.Slice(at, run >= 0 ? 0 : count).Fill(taken is 1 ? packed[read] : (byte)0);
                read += taken;
                at += count;
            }

            _remaining = _remaining[read..];
            return Fault.Unless(at == row.Length, ImagingReason.Malformed, (at, row.Length));
        }
    }

    [Description("Where a mask was painted, how far the layer shows outside that, the share of it the mask can hide, and whether the mask is off")]
    private sealed record LayerMask(Rectangle Window, float Outside, float Density, bool Disabled);

    private sealed record LayerHeader(
        string Name, uint Section, uint Mode, float Opacity, float Fill, bool Visible, bool Clipped, Rectangle Window, Option<LayerMask> Mask, Seq<(short Id, int Length)> Channels);

    private static Fin<PixelFrame> ReadPixels(Rectangle bounds, PixelContent content, Seq<(short Id, int Component)> lanes,
        Map<short, LayerData> channels, OutputDepth depth, PixelExtent canvas, CancellationToken token)
        => PixelExtent.Validated(int.Max(1, bounds.Width), int.Max(1, bounds.Height)).Bind(size =>
            Fault.Unless((long)size.Width * size.Height <= PixelExtent.MaximumPixels, ImagingReason.Oversize, (size.Width, size.Height)).Map(_ => size)).Bind(size => {
                Vector4[] pixels = new Vector4[size.Width * size.Height];
                Span<Vector4> opaque = bounds.Width > 0 && bounds.Height > 0 && content is PixelContent.Colors && !channels.ContainsKey(-1) ? pixels : [];
                opaque.Fill(Vector4.UnitW);
                return lanes.Filter(_ => bounds is { Width: > 0, Height: > 0 })
                    .Choose(lane => channels.Find(lane.Id).Map(plane => (Plane: plane, lane.Component)))
                    .TraverseM(lane => lane.Plane.FromStart().CopyTo(depth, lane.Component, size, pixels, token)).As()
                    .Map(_ => new PixelFrame(bounds.Location, size, canvas, content, pixels));
            });

    // --- [COMPOSITING]

    public static IO<PictureFile.Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<Picture, PixelExtent, IO<PixelFrame>> render)
        => from supported in IO.lift(Fault.Unless(Keys.ContainsKey(depth), ImagingReason.Unsupported, depth))
           let records = Records(layers).Strict()
           from counted in IO.lift(Fault.Unless(records.Count <= MaximumRecords, ImagingReason.Oversize, records.Count))
           from canvas in IO.lift(PixelReader.Canvas(records.Bind(static record => record.Color.ToSeq() + record.Mask.Map(static mask => mask.As(new PixelContent.Values())).ToSeq())))
           let content = new PixelContent.Colors(AlphaConvention.Straight, canvas.Encoding)
           select new PictureFile.Document(depth, layers, PixelReader.Declared(canvas.Extent, content) with {
               Read = region =>
                   from size in IO.lift(PixelExtent.Validated(region.Width, region.Height))
                   let clear = Picture.Of(new PixelFrame(Point.Empty, size, size, new PixelContent.Colors(AlphaConvention.Associated, canvas.Encoding), static block => block.Clear()))
                   from flat in Flattened(layers, clear, clear, region, size)
                   from drawn in render(flat, size)
                   from matched in IO.lift(Fault.Unless(drawn.Size == size && drawn.Extent == size && drawn.Origin == Point.Empty, ImagingReason.Mismatch, (drawn.Window, drawn.Extent, size)))
                   select drawn.Straight.As(content).Placed(region.Location, canvas.Extent),
           });

    [Description("The picture the visible layers give in one part of it, with their pixels read as far as that part reaches")]
    private static IO<Picture> Flattened(Seq<DocumentLayer> layers, Picture backdrop, Picture clear, Rectangle region, PixelExtent size) {
        return Stacks(layers).Filter(static stack => stack.Base is { Visible: true, Opacity: not 0f }).FoldM(backdrop, (under, stack) => Laid(under, stack.Base, stack.Inside));

        IO<Picture> Laid(Picture under, DocumentLayer layer, Seq<DocumentLayer> inside) => layer switch {
            { Mask: var mask } when mask.Exists(held => !held.Window.IntersectsWith(region)) => IO.pure(under),
            DocumentLayer.Raster raster when raster.Pixels.Window.IntersectsWith(region) =>
                from masks in Masks(raster)
                from pixels in Part(raster.Pixels)
                from shown in Filled(Picture.Of(pixels), raster.Fill, inside)
                select (Picture)raster.Mode.Composite(under, shown, raster.Opacity, masks, space: BlendingSpace.Stored),
            DocumentLayer.Raster => IO.pure(under),
            DocumentLayer.Folder { Mode.IsNone: true, Clipped: false } folder when inside.IsEmpty =>
                from masks in Masks(folder)
                from passed in Flattened(folder.Children, under, clear, region, size)
                select BlendingMode.Normal.Mixed(under, passed, folder.Opacity * folder.Fill, masks).IfNone(under),
            DocumentLayer.Folder folder =>
                from masks in Masks(folder)
                from held in Flattened(folder.Children, clear, clear, region, size)
                from shown in Filled(held, folder.Fill, inside)
                select (Picture)folder.Mode.IfNone(BlendingMode.Normal).Composite(under, shown, folder.Opacity, masks, space: BlendingSpace.Stored),
        };

        IO<Picture> Filled(Picture ground, float fill, Seq<DocumentLayer> inside)
            => fill is 1f && inside.IsEmpty ? IO.pure(ground)
                : Flattened(inside, BlendingMode.Normal.Layered(clear, ground.Straight, fill, []), clear, region, size)
                    .Map(Picture (shown) => BlendingMode.Normal.Composite(ground, shown, 1f, [], AlphaComposition.SrcIn));

        IO<Seq<Mask>> Masks(DocumentLayer layer)
            => layer.Mask.Traverse(Part).As().Map(static held => held.Map(static plane =>
                new Mask(MaskOperation.Multiply, MaskKey.Alpha, Some(Picture.Of(plane.As(new PixelContent.Values()))), Inverted: false)).ToSeq());

        IO<PixelFrame> Part(PixelReader pixels) => pixels.Cut(region).Map(frame => frame.Placed(new Point(frame.Origin.X - region.X, frame.Origin.Y - region.Y), size));
    }

    [Description("Layers from the bottom up, each with those that show inside it alone. One with no layer under it stands by itself")]
    private static Seq<(DocumentLayer Base, Seq<DocumentLayer> Inside)> Stacks(Seq<DocumentLayer> layers) {
        (Seq<(DocumentLayer Base, Seq<DocumentLayer> Inside)> stacks, Seq<DocumentLayer> loose) = layers.FoldBack(
            (Stacks: Seq<(DocumentLayer Base, Seq<DocumentLayer> Inside)>(), Inside: Seq<DocumentLayer>()),
            static (held, layer) => layer.Clipped ? (held.Stacks, layer.Cons(held.Inside)) : ((Base: layer, held.Inside).Cons(held.Stacks), Seq<DocumentLayer>()));
        return loose.Map(static layer => (Base: layer with { Clipped = false }, Inside: Seq<DocumentLayer>())) + stacks;
    }

    // --- [WRITING]

    [Description("Layer block of any size, made beside the file and copied to its end, where the tag libtiff wrote a few bytes for then points")]
    public static IO<Unit> Written(PictureFile.Document file, FileMetadata metadata, Stream stream)
        => (from seekable in IO.lift(Fault.Unless(stream is { CanRead: true, CanSeek: true }, ImagingReason.Unsupported, nameof(Stream.CanRead)))
            from block in use(static () => Spooled())
            from described in Described(file, block)
            from fields in IO.lift(TiffFiles.RgbFields(file.Merged.Content.Encoding, metadata))
            from merged in TiffFiles.Strips(stream, Seq(file.Merged), file.Depth, 4, metadata, fields.Add((SourceField.Tag, [DataBlock.Length, DataBlock.ToArray()])), beside: block.Length)
            from start in IO.lift(() => stream.Position = (stream.Length + 1L) & ~1L)
            from copied in Appended(block, stream)
            from pointed in IO.lift(() => Pointed(stream, start, block.Length))
            select pointed).Bracket();

    private static FileStream Spooled()
        => new(Path.Join(Path.GetTempPath(), Path.GetRandomFileName()), FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 1 << 16, FileOptions.DeleteOnClose | FileOptions.Asynchronous);

    private static IO<long> Appended(Stream source, Stream target)
        => IO.liftAsync(async environment => {
            source.Position = 0L;
            await source.CopyToAsync(target, environment.Token).ConfigureAwait(false);
            return source.Length;
        });

    private static Fin<Unit> Pointed(Stream stream, long start, long length) {
        using BinaryReader reader = new(stream, Encoding.ASCII, leaveOpen: true);
        using BinaryWriter writer = new(stream, Encoding.ASCII, leaveOpen: true);
        stream.Position = sizeof(ushort);
        bool large = reader.ReadUInt16() is 43;
        stream.Position = large ? 8L : 4L;
        long directory = stream.Position = large ? reader.ReadInt64() : reader.ReadUInt32();
        int entries = large ? checked((int)reader.ReadInt64()) : reader.ReadUInt16();
        return from entry in toSeq(Enumerable.Range(0, entries)).Map(index => directory + (large ? 8L + 20L * index : 2L + 12L * index))
                   .Find(at => {
                       stream.Position = at;
                       return reader.ReadUInt16() == (ushort)SourceField.Tag;
                   }).ToFin(Fault.Of(ImagingReason.Missing, SourceField.Tag))
               from fits in Fault.Unless(large || start + length <= uint.MaxValue, ImagingReason.Oversize, start + length)
               select Stated(entry + 2L * sizeof(ushort));

        Unit Stated(long at) {
            stream.Position = at;
            ReadOnlySpan<byte> stated = large ? Words((ulong)length, (ulong)start) : Words((uint)length, (uint)start);
            writer.Write(stated);
            return unit;
        }
    }

    private static IO<Unit> Described(PictureFile.Document file, Stream block) {
        (uint layersKey, uint transparencyKey) = Keys[file.Depth];
        Seq<LayerRecord> records = Records(file.Layers).Strict();
        return from reserved in IO.lift(() => Lead(0L, records.Map(static record => record.Fields(record.Channels.Map(static _ => 0u)))))
               from lengths in records.MapM(record => record.Color.Match(
                   Some: pixels => Coded(file.Depth, pixels, s_colorChannels.Map(static channel => channel.Component), block),
                   None: () => IO.lift(() => {
                       block.Write(new byte[s_colorChannels.Count * sizeof(ushort)]);
                       return s_colorChannels.Map(static _ => (uint)sizeof(ushort));
                   })).Bind(color => record.Mask.Match(Some: mask => Coded(file.Depth, mask, [3], block).Map(coverage => color + coverage), None: () => IO.pure(color))))
               let layered = (block.Length - DataBlock.Length - 6L * sizeof(uint) + 1L) & ~1L
               from fits in IO.lift(Fault.Unless(layered <= uint.MaxValue, ImagingReason.Oversize, layered))
               from stated in IO.lift(() => {
                   block.SetLength((DataBlock.Length + 6L * sizeof(uint) + layered + 3L) & ~3L);
                   return Lead(layered, records.Zip(lengths).Map(static row => row.First.Fields(row.Second)));
               })
               select unit;

        Unit Lead(long size, Seq<byte[]> fields) {
            block.Position = 0L;
            block.Write([.. DataBlock, .. Words(s_signature, transparencyKey, 0u, s_signature, layersKey, (uint)size), .. Words((short)-records.Count)]);
            return fields.Iter(row => block.Write(row));
        }
    }

    [Description("Planes of a picture one after another, each compressed as its strips are read")]
    private static IO<Seq<uint>> Coded(OutputDepth depth, PixelReader pixels, Seq<int> components, Stream block)
        => (from whole in IO.lift(pixels.Rebased())
            from planes in components.MapM(component => use(static () => Spooled()).Map(spool => (Component: component, Spool: spool)))
            from compressed in (
                from lanes in planes.MapM(plane => use(() => {
                    plane.Spool.Write(depth == OutputDepth.UInt8 ? [2, 0] : [3, 0]);
                    return new ZLibStream(plane.Spool, CompressionLevel.Optimal, leaveOpen: true);
                }).Map(zlib => (plane.Component, Zlib: zlib)))
                from written in PixelReader.Bands([whole], 1, (_, band, frame) => IO.lift(() => {
                    PixelFrame straight = frame.Straight;
                    Parallel.ForEach(lanes.AsEnumerable(), lane => Encoded(depth, straight, band, lane.Component, lane.Zlib));
                }))
                select written).Bracket()
            from lengths in planes.MapM(plane => Appended(plane.Spool, block))
            select lengths.Map(static length => checked((uint)length)).Strict()).Bracket();

    private static void Encoded(OutputDepth depth, PixelFrame frame, (int Top, int Bottom) band, int component, Stream coded) {
        int width = frame.Extent.Width;
        bool predicted = depth != OutputDepth.UInt8;
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(width);
        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(checked(width * depth.SampleBytes));
        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(predicted ? encoded.Memory.Length : 0);
        for (int y = band.Top; y < band.Bottom; y++) {
            MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(y - frame.Origin.Y).Slice(-frame.Origin.X, width)).AsSpan2D(width, 4).GetColumn(component).CopyTo(samples.Span);
            depth.Encode(samples.Span, encoded.Span);
            Span<byte> bytes = (predicted ? depth.Predicted(encoded.Memory, 1, scratch.Memory) : encoded.Memory).Span;
            depth.ToBigEndian(depth.Predictor is Predictor.HORIZONTAL ? bytes : []);
            coded.Write(bytes);
        }
    }

    // --- [RECORDS]

    private static Seq<LayerRecord> Records(Seq<DocumentLayer> held)
        => held.Bind(static layer => layer switch {
            DocumentLayer.Raster raster => Seq(new LayerRecord(raster.Name, raster.Mode.BlendModeKey, raster.Opacity, raster.Visible, []) {
                Color = Some(raster.Pixels), Fill = raster.Fill, Mask = raster.Mask, Clipped = raster.Clipped,
            }),
            DocumentLayer.Folder folder => [
                new LayerRecord("</Layer group>", BlendingMode.Normal.BlendModeKey, 1f, Visible: true, [3u]),
                .. Records(folder.Children),
                new LayerRecord(folder.Name, folder.Mode.IfNone(BlendingMode.Normal).BlendModeKey, folder.Opacity, folder.Visible,
                    [folder.Open ? 1u : 2u, s_signature, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(s_pass)]) { Fill = folder.Fill, Mask = folder.Mask, Clipped = folder.Clipped },
            ],
        });

    private sealed record LayerRecord(string Name, uint Mode, float Opacity, bool Visible, Seq<uint> Section) {
        internal Option<PixelReader> Color { get; init; }
        internal float Fill { get; init; } = 1f;
        internal Option<PixelReader> Mask { get; init; }
        internal bool Clipped { get; init; }
        internal Seq<short> Channels => s_colorChannels.Map(static channel => channel.Id) + Mask.Map(static _ => MaskChannel).ToSeq();

        internal byte[] Fields(Seq<uint> lengths) {
            static byte[] Edges(Rectangle rectangle) => Words(rectangle.Top, rectangle.Left, rectangle.Bottom, rectangle.Right);
            static byte Share(float held) => byte.CreateSaturating(float.Round(held * byte.MaxValue, MidpointRounding.ToEven));
            byte[] bytes = s_macRoman.GetBytes(Name);
            ReadOnlySpan<byte> pascal = bytes.AsSpan(0, int.Min(bytes.Length, byte.MaxValue));
            ReadOnlySpan<byte> unicode = Encoding.Unicode.GetBytes(Name);
            byte[] extra = [
                .. Mask.Match(Some: static mask => [.. Words(20u), .. Edges(mask.Window), .. Words(0u)], None: static () => Words(0u)), .. Words(0u),
                (byte)pascal.Length, .. pascal, .. new byte[~pascal.Length & 3],
                .. Words(s_signature, s_unicode, (uint)((sizeof(uint) + unicode.Length + 3) & ~3), (uint)Name.Length), .. unicode, .. new byte[unchecked(-unicode.Length) & 3],
                .. Words(s_signature, s_fill, (uint)sizeof(uint)), Share(Fill), 0, 0, 0,
                .. Section.IsEmpty ? [] : Words([s_signature, s_section, (uint)(sizeof(uint) * Section.Count), .. Section]),
            ];
            return [
                .. Edges(Color.Map(static pixels => pixels.Window).IfNone(Rectangle.Empty)), .. Words((ushort)Channels.Count),
                .. Channels.Zip(lengths).Bind(static channel => toSeq([.. Words(channel.First), .. Words(channel.Second)])),
                .. Words(s_signature, Mode), Share(Opacity), (byte)(Clipped ? 1 : 0), (byte)((Visible ? 8 : 10) + (Section.IsEmpty ? 0 : 16)), 0,
                .. Words((uint)extra.Length), .. extra,
            ];
        }
    }

    private static byte[] Words<T>(params ReadOnlySpan<T> words) where T : unmanaged, IBinaryInteger<T> {
        byte[] bytes = MemoryMarshal.AsBytes(words).ToArray();
        Span<byte> swap = BitConverter.IsLittleEndian ? [] : bytes;
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(Unsafe.SizeOf<T>() is 2 ? swap : []), MemoryMarshal.Cast<byte, ushort>(swap));
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, uint>(Unsafe.SizeOf<T>() is 4 ? swap : []), MemoryMarshal.Cast<byte, uint>(swap));
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ulong>(Unsafe.SizeOf<T>() is 8 ? swap : []), MemoryMarshal.Cast<byte, ulong>(swap));
        return bytes;
    }
}
