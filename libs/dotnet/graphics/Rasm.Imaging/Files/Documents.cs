using System.Buffers.Binary;
using System.Collections.Generic;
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
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DocumentLayer {
    private DocumentLayer(string name, float opacity, bool visible) => (Name, Opacity, Visible) = (name, opacity, visible);

    public string Name { get; }
    public float Opacity { get; }
    public bool Visible { get; }

    public sealed record Raster(string Name, PixelFrame Frame, BlendingMode Mode, float Opacity, bool Visible) : DocumentLayer(Name, Opacity, Visible) {
        public Option<PixelFrame> Mask { get; init; }
    }

    public sealed record Folder(string Name, Option<BlendingMode> Mode, float Opacity, bool Visible, bool Open, Seq<DocumentLayer> Children) : DocumentLayer(Name, Opacity, Visible);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Documents {
    private const int MaximumRecords = 8000;
    private const short MaskChannel = -2;
    private static TiffTag ImageSourceData => SourceField.Tag;
    private static readonly uint s_signature = BinaryPrimitives.ReadUInt32BigEndian("8BIM"u8);
    private static readonly Encoding s_macRoman = CodePagesEncodingProvider.Instance.GetEncoding(10000) ?? throw new UnreachableException("Mac Roman missing from CodePagesEncodingProvider");
    internal static FrozenDictionary<OutputDepth, (uint Layers, uint Transparency)> Keys { get; } = new Dictionary<OutputDepth, (uint Layers, uint Transparency)> {
        [OutputDepth.UInt8] = (BinaryPrimitives.ReadUInt32BigEndian("Layr"u8), BinaryPrimitives.ReadUInt32BigEndian("MTrn"u8)),
        [OutputDepth.UInt16] = (BinaryPrimitives.ReadUInt32BigEndian("Lr16"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt16"u8)),
        [OutputDepth.Float32] = (BinaryPrimitives.ReadUInt32BigEndian("Lr32"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt32"u8)),
    }.ToFrozenDictionary();
    internal static TiffFieldInfo SourceField { get; } = new((TiffTag)(ushort)ExifTag.ImageSourceData, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2,
        TiffType.UNDEFINED, FieldBit.Custom, okToChange: true, passCount: true, nameof(ExifTag.ImageSourceData));
    private static readonly Seq<(short Id, int Component)> s_colorChannels = [(-1, 3), (0, 0), (1, 1), (2, 2)];
    private static readonly Seq<(short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> s_groupChannels =
        s_colorChannels.Map(static channel => (channel.Id, Rectangle.Empty, new ReadOnlyMemory<byte>(new byte[sizeof(ushort)]))).Strict();

    private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

    // --- [READING]

    private static readonly uint s_unicode = BinaryPrimitives.ReadUInt32BigEndian("luni"u8);
    private static readonly uint s_section = BinaryPrimitives.ReadUInt32BigEndian("lsct"u8);
    private static readonly uint s_nestedSection = BinaryPrimitives.ReadUInt32BigEndian("lsdk"u8);
    private static readonly uint s_pass = BinaryPrimitives.ReadUInt32BigEndian("pass"u8);
    private static readonly FrozenDictionary<uint, BlendingMode> s_modes = BlendingMode.Items.ToFrozenDictionary(static mode => mode.BlendModeKey);

    internal static IO<Seq<string>> LayerNames(Stream stream, string path)
        => (from tiff in TiffFiles.Opened(stream, path, "r")
            from headers in Headers(tiff)
            select headers.ToSeq().Bind(static directory => directory.Layers.Filter(static layer => layer.Section is not 3)
                .Map(static layer => layer.Name)).Strict()).Bracket();

    internal static IO<ImageFile.Document> Read(string path)
        => ImageFile.Opened(
            path,
            _ => IO.fail<ImageFile.Document>(Fault.Of(ImagingReason.Unsupported, path)),
            static (stream, name) => (
                from tiff in TiffFiles.Opened(stream, name, "r")
                from headers in Headers(tiff)
                from directory in IO.lift(headers.ToFin(Fault.Of(ImagingReason.Missing, ImageSourceData)))
                from pixels in TiffFiles.Pixels(tiff, name)
                from merged in IO.lift(pixels.ToFin(Fault.Of(ImagingReason.Unsupported, TiffTag.ICCPROFILE)))
                from layers in IO.lift(Fin<Seq<DocumentLayer>> (environment) => directory.Layers.FoldM(Seq(Seq<DocumentLayer>()), (groups, layer) =>
                    layer.Appended(groups, directory.Data, directory.Depth, merged, environment.Token)).As().Bind(Fin<Seq<DocumentLayer>> (groups) =>
                        groups is [var root] ? root : Fault.Of(ImagingReason.Malformed, groups.Count)))
                select new ImageFile.Document(directory.Depth, layers, merged)).Bracket(),
            static (_, name) => IO.fail<ImageFile.Document>(Fault.Of(ImagingReason.Unsupported, name)));

    private static IO<Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)>> Headers(Tiff tiff)
        => IO.lift(() => tiff.GetField(ImageSourceData) is [_, var bytes]
            ? LayerData.Directory(bytes.GetBytes())
            : Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)>.None);

    private sealed class LayerData(ReadOnlyMemory<byte> source, bool littleEndian) {
        private ReadOnlyMemory<byte> _remaining = source;

        public static Fin<Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)>> Directory(ReadOnlyMemory<byte> bytes)
            => from _ in Fault.Unless(bytes.Span.StartsWith(DataBlock), ImagingReason.Malformed, ImageSourceData)
               let source = bytes[DataBlock.Length..]
               from blocks in new LayerData(source, source.Span.StartsWith("MIB8"u8)).Blocks(4)
               from directory in blocks.Choose(static block => toSeq(Keys).Find(pair => pair.Value.Layers == block.Key)
                   .Map(pair => (Depth: pair.Key, block.Data))).Head.Traverse(static held =>
                   from rawCount in held.Data.Word<short>()
                   let count = int.Abs(rawCount)
                   from bounded in Fault.Unless(count <= MaximumRecords, ImagingReason.Malformed, count)
                   from layers in toSeq(Range(0, count)).TraverseM(_ => held.Data.Header()).As()
                   select (held.Depth, layers, held.Data)).As()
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
               from coverage in mask._remaining.IsEmpty ? Option<Rectangle>.None : mask.Window().Map(Some)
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
               select new LayerHeader(name, section.Kind, section.Blend, flags.Span[0] / (float)byte.MaxValue, (flags.Span[2] & 2) is 0, window, coverage, [.. channels]);

        private Fin<string> Name()
            => from chars in Word<int>()
               from valid in Fault.Unless(chars >= 0 && chars <= _remaining.Length / sizeof(char), ImagingReason.Malformed, chars)
               from bytes in Take(chars * sizeof(char))
               select (littleEndian ? Encoding.Unicode : Encoding.BigEndianUnicode).GetString(bytes.Span).TrimEnd('\0');

        private Fin<(uint Kind, uint Blend)> Section(uint mode)
            => from kind in Word<uint>()
               from blend in _remaining.Length >= 2 * sizeof(uint) ? Key() : mode
               select (Kind: kind, Blend: blend);

        public Fin<Map<short, LayerData>> Channels((short Id, int Length)[] channels, string name)
            => toSeq(channels).FoldM((Offset: 0, Planes: Map<short, LayerData>()), (held, channel) =>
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
                    : Try.lift(() => data.ReadByte()).Run().MapFail(static error => Fault.Of(ImagingReason.Malformed, ImageSourceData, inner: error))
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
            }).Run().MapFail(static error => Fault.Of(ImagingReason.Malformed, ImageSourceData, inner: error));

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

    private sealed record LayerHeader(
        string Name, uint Section, uint Mode, float Opacity, bool Visible, Rectangle Window, Option<Rectangle> Mask, (short Id, int Length)[] Channels) {
        public Fin<Seq<Seq<DocumentLayer>>> Appended(Seq<Seq<DocumentLayer>> groups, LayerData data, OutputDepth depth, PixelFrame merged, CancellationToken token)
            => data.Channels(Channels, Name).Bind(Fin<Seq<Seq<DocumentLayer>>> (channels) => {
                return (Section, groups) switch {
                    (0, _) when Mask.IsSome != channels.ContainsKey(MaskChannel) => Fault.Of(ImagingReason.Malformed, (Name, MaskChannel)),
                    (3, _) => Seq<DocumentLayer>().Cons(groups),
                    (1 or 2, [var children, var parent, ..]) => Blend().Map(mode =>
                        parent.Add(new DocumentLayer.Folder(Name, mode, Opacity, Visible, Section is 1, children)).Cons(groups.Skip(2))),
                    (0, [var siblings, ..]) =>
                        from mode in Blend().Bind(held => held.ToFin(Fault.Of(ImagingReason.Unsupported, Mode)))
                        from frame in Pixels(Window, new PixelContent.Colors(AlphaConvention.Straight, merged.Content.Encoding), s_colorChannels)
                        from mask in Mask.Traverse(window =>
                            Pixels(window, new PixelContent.Values(), [(MaskChannel, 3)])).As()
                        select siblings.Add(new DocumentLayer.Raster(Name, frame, mode, Opacity, Visible) { Mask = mask }).Cons(groups.Skip(1)),
                    _ => Fault.Of(ImagingReason.Malformed, (Section, Name)),
                };

                Fin<Option<BlendingMode>> Blend()
                    => Mode == s_pass ? Option<BlendingMode>.None : s_modes.TryGetValue(Mode, out BlendingMode? mode)
                        ? Some(mode) : Fault.Of(ImagingReason.Unsupported, (Name, Mode));

                Fin<PixelFrame> Pixels(Rectangle bounds, PixelContent content, Seq<(short Id, int Component)> lanes)
                    => PixelExtent.Validated(int.Max(1, bounds.Width), int.Max(1, bounds.Height)).Bind(size => {
                        Vector4[] pixels = new Vector4[size.Width * size.Height];
                        Span<Vector4> opaque = bounds.Width > 0 && bounds.Height > 0 && content is PixelContent.Colors && !channels.ContainsKey(-1) ? pixels : [];
                        opaque.Fill(Vector4.UnitW);
                        return lanes.Filter(_ => bounds is { Width: > 0, Height: > 0 })
                            .Choose(lane => channels.Find(lane.Id).Map(plane => (Plane: plane, lane.Component)))
                            .TraverseM(lane => lane.Plane.CopyTo(depth, lane.Component, size, pixels, token)).As()
                            .Map(_ => new PixelFrame(bounds.Location, size, merged.Extent, content, pixels));
                    });
            });
    }

    // --- [COMPOSITION]

    public static IO<ImageFile.Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render)
        => from supported in IO.lift(Fault.Unless(Keys.ContainsKey(depth), ImagingReason.Unsupported, depth))
           let records = Counted(layers)
           from counted in IO.lift(Fault.Unless(records <= MaximumRecords, ImagingReason.Oversize, records))
           from canvas in IO.lift(ImageFile.Canvas(Rasters(layers).Bind(static raster =>
               raster.Frame.Cons(raster.Mask.Map(static mask => mask.As(new PixelContent.Values())).ToSeq()))))
           let extent = canvas.Frame.Extent
           let content = new PixelContent.Colors(AlphaConvention.Associated, canvas.Encoding)
           let clear = PixelPass.Of(new PixelFrame(Point.Empty, extent, extent, content, new Vector4[extent.Width * extent.Height]))
           from composite in render(Flatten(layers, clear, clear), extent)
           from matched in IO.lift(Fault.Unless(composite.Size == extent && composite.Extent == extent && composite.Origin == Point.Empty,
               ImagingReason.Mismatch, (composite.Window, composite.Extent, extent)))
           select new ImageFile.Document(depth, layers, composite.As(composite.Content.Encoded(canvas.Encoding)));

    public static IO<Unit> Written(ImageFile.Document file, FileMetadata metadata, Stream stream)
        => from block in IO.lift(Fin<byte[]> (environment) => SourceData(file, environment.Token))
           from fields in IO.lift(TiffFiles.RgbFields(file.Merged.Content.Encoding, metadata))
           from written in TiffFiles.Strips(stream, file.Merged, file.Depth, 4, Compression.ADOBE_DEFLATE, metadata, fields.Add((ImageSourceData, [block.Length, block])))
           select written;

    private static int Counted(Seq<DocumentLayer> layers) => layers.Sum(static layer => layer switch { DocumentLayer.Raster => 1, DocumentLayer.Folder folder => 2 + Counted(folder.Children) });

    private static Seq<DocumentLayer.Raster> Rasters(Seq<DocumentLayer> layers)
        => layers.Bind(static layer => layer switch { DocumentLayer.Raster raster => Seq(raster), DocumentLayer.Folder folder => Rasters(folder.Children) });

    private static PixelPass Flatten(Seq<DocumentLayer> layers, PixelPass backdrop, PixelPass clear)
        => layers.Filter(static layer => layer.Visible && layer.Opacity is not 0f).Fold(backdrop, (under, layer) => layer switch {
            DocumentLayer.Raster raster => raster.Mode.Composite(
                under,
                PixelPass.Of(raster.Frame),
                raster.Opacity,
                raster.Mask.Map(static plane => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(PixelPass.Of(plane.As(new PixelContent.Values()))), Inverted: false)).ToSeq()),
            DocumentLayer.Folder folder => folder.Mode.Match(
                Some: mode => mode.Composite(under, Flatten(folder.Children, clear, clear), folder.Opacity, []),
                None: () => BlendingMode.Normal.Mixed(under, Flatten(folder.Children, under, clear), folder.Opacity, []).IfNone(under)),
        });

    // --- [WRITING]

    private static Fin<byte[]> SourceData(ImageFile.Document file, CancellationToken token) {
        (uint layersKey, uint transparencyKey) = Keys[file.Depth];
        Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> records = Records(
                file.Layers,
                Rasters(file.Layers).AsEnumerable().Distinct<DocumentLayer.Raster>(ReferenceEqualityComparer.Instance)
                    .SelectMany(static raster => {
                        PixelFrame frame = raster.Frame.Straight;
                        return s_colorChannels.Map(channel => (Layer: raster, Frame: frame, channel.Id, channel.Component))
                            + raster.Mask.Map(mask => (Layer: raster, Frame: mask, Id: MaskChannel, Component: 3)).ToSeq();
                    })
                    .AsParallel().AsOrdered().Select(plane => (plane.Layer, plane.Id, plane.Frame.Window, Data: Encoded(file.Depth, plane.Frame, plane.Component, token))).AsSequential()
                    .ToLookup(static coded => coded.Layer, static coded => (coded.Id, coded.Window, coded.Data), (IEqualityComparer<DocumentLayer.Raster>)ReferenceEqualityComparer.Instance))
            .Strict();
        Seq<ReadOnlyMemory<byte>> parts = records.Map(static record => new ReadOnlyMemory<byte>(record.Fields)) + records.Bind(static record => record.Data);
        long info = sizeof(short) + parts.Sum(static part => (long)part.Length);
        long layered = info + (info & 1);
        long size = (DataBlock.Length + 6 * sizeof(uint) + layered + 3) & ~3L;
        return token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(size <= System.Array.MaxLength, ImagingReason.Oversize, size).Map(_ => Assembled());

        byte[] Assembled() {
            byte[] block = new byte[size];
            using MemoryStream stream = new(block);
            using BinaryWriter writer = new(stream);
            writer.Write(DataBlock);
            writer.Write(s_signature);
            writer.Write(transparencyKey);
            writer.Write(0u);
            writer.Write(s_signature);
            writer.Write(layersKey);
            writer.Write((uint)layered);
            writer.Write((short)-records.Count);
            _ = parts.Iter(void (ReadOnlyMemory<byte> part) => stream.Write(part.Span));
            return block;
        }
    }

    private static Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> Records(
        Seq<DocumentLayer> held, ILookup<DocumentLayer.Raster, (short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> channels)
        => held.Bind(layer => layer switch {
            DocumentLayer.Raster raster => Seq(Record(toSeq(channels[raster]).Strict(), raster.Mode.BlendModeKey, raster.Opacity, raster.Visible, raster.Name, [])),
            DocumentLayer.Folder folder => [
                Record(s_groupChannels, BlendingMode.Normal.BlendModeKey, 1f, visible: true, "</Layer group>", [3u]),
                .. Records(folder.Children, channels),
                Record(
                    s_groupChannels, folder.Mode.IfNone(BlendingMode.Normal).BlendModeKey, folder.Opacity, folder.Visible,
                    folder.Name, [folder.Open ? 1u : 2u, s_signature, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(s_pass)]),
            ],
        });

    private static (byte[] Fields, Seq<ReadOnlyMemory<byte>> Data) Record(
        Seq<(short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> planes, uint mode, float opacity, bool visible, string name, Seq<uint> section) {
        static byte[] Edges(Rectangle rectangle) => Words(rectangle.Top, rectangle.Left, rectangle.Bottom, rectangle.Right);
        byte[] bytes = s_macRoman.GetBytes(name);
        ReadOnlySpan<byte> pascal = bytes.AsSpan(0, int.Min(bytes.Length, byte.MaxValue));
        ReadOnlySpan<byte> unicode = Encoding.Unicode.GetBytes(name);
        byte[] extra = [
            .. planes.Find(static plane => plane.Id is MaskChannel).Match(Some: static plane => [.. Words(20u), .. Edges(plane.Window), .. Words(0u)], None: static () => Words(0u)), .. Words(0u),
            (byte)pascal.Length, .. pascal, .. new byte[~pascal.Length & 3],
            .. Words(s_signature, s_unicode, (uint)((sizeof(uint) + unicode.Length + 3) & ~3), (uint)name.Length), .. unicode, .. new byte[unchecked(-unicode.Length) & 3],
            .. section.IsEmpty ? [] : Words([s_signature, s_section, (uint)(sizeof(uint) * section.Count), .. section]),
        ];
        return ([
            .. Edges(planes[0].Window), .. Words((ushort)planes.Count), .. planes.Bind(static plane => toSeq([.. Words(plane.Id), .. Words((uint)plane.Data.Length)])),
            .. Words(s_signature, mode), byte.CreateSaturating(float.Round(opacity * byte.MaxValue, MidpointRounding.ToEven)), 0, (byte)((visible ? 8 : 10) + (section.IsEmpty ? 0 : 16)), 0,
            .. Words((uint)extra.Length), .. extra,
        ], planes.Map(static plane => plane.Data));
    }

    private static byte[] Words<T>(params ReadOnlySpan<T> words) where T : unmanaged, IBinaryInteger<T> {
        byte[] bytes = MemoryMarshal.AsBytes(words).ToArray();
        Span<byte> swap = BitConverter.IsLittleEndian ? [] : bytes;
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(Unsafe.SizeOf<T>() is 2 ? swap : []), MemoryMarshal.Cast<byte, ushort>(swap));
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, uint>(Unsafe.SizeOf<T>() is 4 ? swap : []), MemoryMarshal.Cast<byte, uint>(swap));
        return bytes;
    }

    private static ReadOnlyMemory<byte> Encoded(OutputDepth depth, PixelFrame frame, int component, CancellationToken token) {
        int width = frame.Size.Width;
        bool predicted = depth != OutputDepth.UInt8;
        using MemoryStream output = new();
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(width);
        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(checked(width * depth.SampleBytes));
        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(predicted ? encoded.Memory.Length : 0);
        output.Write(predicted ? [3, 0] : [2, 0]);
        using (ZLibStream zlib = new(output, CompressionLevel.Optimal, leaveOpen: true))
            Range(0, frame.Size.Height).AsIterable().TakeWhile(_ => !token.IsCancellationRequested).Iter(y => {
                ReadOnlySpan2D<float> row = MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(y)).AsSpan2D(width, 4);
                row.GetColumn(component).CopyTo(samples.Span);
                depth.Encode(samples.Span, encoded.Span);
                Span<byte> bytes = (predicted ? depth.Predicted(encoded.Memory, 1, scratch.Memory) : encoded.Memory).Span;
                depth.ToBigEndian(depth.Predictor is Predictor.HORIZONTAL ? bytes : []);
                zlib.Write(bytes);
            });
        return output.GetBuffer().AsMemory(0, (int)output.Length);
    }
}
