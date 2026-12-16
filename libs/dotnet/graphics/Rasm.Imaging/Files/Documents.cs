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
    private const TiffTag ImageSourceData = (TiffTag)37724;
    private static readonly uint s_signature = BinaryPrimitives.ReadUInt32BigEndian("8BIM"u8);
    private static readonly Encoding s_macRoman = CodePagesEncodingProvider.Instance.GetEncoding(10000) ?? throw new UnreachableException("Mac Roman missing from CodePagesEncodingProvider");
    internal static FrozenDictionary<OutputDepth, (uint Layers, uint Transparency)> Keys { get; } = new Dictionary<OutputDepth, (uint Layers, uint Transparency)> {
        [OutputDepth.UInt8] = (BinaryPrimitives.ReadUInt32BigEndian("Layr"u8), BinaryPrimitives.ReadUInt32BigEndian("MTrn"u8)),
        [OutputDepth.UInt16] = (BinaryPrimitives.ReadUInt32BigEndian("Lr16"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt16"u8)),
        [OutputDepth.Float32] = (BinaryPrimitives.ReadUInt32BigEndian("Lr32"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt32"u8)),
    }.ToFrozenDictionary();
    private static readonly Seq<TiffFieldInfo> s_sourceField = [
        new(ImageSourceData, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2, TiffType.UNDEFINED, FieldBit.Custom, okToChange: true, passCount: true, "ImageSourceData"),
    ];
    private static readonly Seq<(short Id, int Component)> s_colorChannels = [(-1, 3), (0, 0), (1, 1), (2, 2)];
    private static readonly Seq<(short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> s_groupChannels = s_colorChannels.Map(static channel => (channel.Id, Rectangle.Empty, new ReadOnlyMemory<byte>(new byte[sizeof(ushort)]))).Strict();

    private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

    // --- [READING]

    private static readonly uint s_unicode = BinaryPrimitives.ReadUInt32BigEndian("luni"u8);
    private static readonly uint s_section = BinaryPrimitives.ReadUInt32BigEndian("lsct"u8);
    private static readonly uint s_pass = BinaryPrimitives.ReadUInt32BigEndian("pass"u8);
    private static readonly FrozenDictionary<uint, BlendingMode> s_modes = BlendingMode.Items.ToFrozenDictionary(static mode => mode.BlendModeKey);

    internal static IO<Seq<string>> LayerNames(Stream stream, string path)
        => (from tiff in TiffFiles.Opened(stream, path, "r")
            from headers in Headers(tiff)
            select headers.ToSeq().Bind(static directory => directory.Layers.Filter(static layer => layer.Section is not 3)
                .Map(static layer => layer.Name)).Strict()).Bracket();

    internal static IO<ImageFile.Document> Read(string path)
        => ImageFile.Opened<ImageFile.Document>(path, _ => IO.fail<ImageFile.Document>(Fault.Of(ImagingReason.Unsupported, path)), Read, static (_, name) =>
            IO.fail<ImageFile.Document>(Fault.Of(ImagingReason.Unsupported, name)));

    private static IO<ImageFile.Document> Read(Stream stream, string path)
        => (from tiff in TiffFiles.Opened(stream, path, "r")
            from headers in Headers(tiff)
            from directory in IO.lift(headers.ToFin(Fault.Of(ImagingReason.Missing, ImageSourceData)))
            from pixels in TiffFiles.Pixels(tiff, path)
            from merged in IO.lift(pixels.ToFin(Fault.Of(ImagingReason.Unsupported, TiffTag.ICCPROFILE)))
            from layers in IO.lift(Fin<Seq<DocumentLayer>> (environment) => directory.Layers.FoldM(Seq(Seq<DocumentLayer>()), (groups, layer) =>
                layer.Appended(groups, directory.Data, directory.Depth, merged, environment.Token)).As().Bind(Fin<Seq<DocumentLayer>> (groups) =>
                    groups is [var root] ? root : Fault.Of(ImagingReason.Malformed, groups.Count)))
                .Catch(static error => error.IsExceptional && !error.HasException<OperationCanceledException>(), error =>
                    IO.fail<Seq<DocumentLayer>>(Fault.Of(error.HasException<NotSupportedException>() ? ImagingReason.Unsupported : ImagingReason.Malformed, path, inner: error)))
            let keys = Keys[directory.Depth]
            select new ImageFile.Document((directory.Depth, keys.Layers, keys.Transparency), layers, merged)).Bracket();

    private static IO<Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)>> Headers(Tiff tiff)
        => IO.lift(Fin<Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)>> () => {
            FieldValue[]? tag = tiff.GetField(ImageSourceData);
            return tag is [_, var bytes]
                ? Try.lift(() => LayerData.Directory(bytes.GetBytes())).Run()
                    .MapFail(static error => Fault.Of(ImagingReason.Malformed, ImageSourceData, inner: error))
                : Option<(OutputDepth, Seq<LayerHeader>, LayerData)>.None;
        });

    private sealed class LayerData(ReadOnlyMemory<byte> source, bool littleEndian) {
        private ReadOnlyMemory<byte> _remaining = source;

        public static Option<(OutputDepth Depth, Seq<LayerHeader> Layers, LayerData Data)> Directory(ReadOnlyMemory<byte> bytes) {
            LayerData blocks = bytes.Span.StartsWith(DataBlock)
                ? new(bytes[DataBlock.Length..], bytes.Span[DataBlock.Length..].StartsWith("MIB8"u8))
                : throw new InvalidDataException(nameof(ImageSourceData));
            return toSeq(blocks.Blocks(4)).Choose(block => toSeq(Keys).Find(pair => pair.Value.Layers == block.Key)
                .Map(pair => (Depth: pair.Key, block.Data))).Head.Map(held => {
                    int count = int.Abs(held.Data.Word<short>());
                    Seq<LayerHeader> layers = count <= MaximumRecords
                        ? toSeq(Enumerable.Range(0, count).Select(_ => held.Data.Header()).ToArray())
                        : throw new InvalidDataException(nameof(count));
                    return (held.Depth, layers, held.Data);
                });
        }

        private LayerData Slice(int length) => new(Take(length), littleEndian);

        private ReadOnlyMemory<byte> Take(int length) {
            ReadOnlyMemory<byte> held = length >= 0 && length <= _remaining.Length
                ? _remaining[..length] : throw new InvalidDataException(FormattableString.Invariant($"Block requires {length} bytes with {_remaining.Length} remaining"));
            _remaining = _remaining[length..];
            return held;
        }

        private T Word<T>() where T : unmanaged, IBinaryInteger<T> {
            ReadOnlySpan<byte> word = Take(Unsafe.SizeOf<T>()).Span;
            return littleEndian ? T.ReadLittleEndian(word, !T.IsNegative(T.AllBitsSet)) : T.ReadBigEndian(word, !T.IsNegative(T.AllBitsSet));
        }

        private uint Key()
            => Word<uint>() == s_signature ? Word<uint>() : throw new InvalidDataException(nameof(ImageSourceData));

        private IEnumerable<(uint Key, LayerData Data)> Blocks(int alignment)
            => Enumerable.InfiniteSequence(0, 1).TakeWhile(_ => !_remaining.IsEmpty).Select(_ => {
                uint key = Key();
                int length = Word<int>();
                LayerData data = Slice(length);
                Take(-length & (alignment - 1));
                return (key, data);
            });

        private Rectangle Window() {
            (int top, int left, int bottom, int right) = (Word<int>(), Word<int>(), Word<int>(), Word<int>());
            return right >= left && bottom >= top
                ? new Rectangle(left, top, checked(right - left), checked(bottom - top))
                : throw new InvalidDataException(nameof(Window));
        }

        private LayerHeader Header() {
            Rectangle window = Window();
            (short Id, int Length)[] channels = [.. Enumerable.Range(0, Word<ushort>()).Select(_ => (Word<short>(), Word<int>()))];
            uint mode = Key();
            ReadOnlySpan<byte> flags = Take(4).Span;
            LayerData extra = Slice(Word<int>());
            LayerData mask = extra.Slice(extra.Word<int>());
            Option<Rectangle> coverage = mask._remaining.IsEmpty ? None : Some(mask.Window());
            extra.Take(extra.Word<int>());
            int length = extra.Word<byte>();
            string legacy = s_macRoman.GetString(extra.Take(length).Span);
            extra.Take(~length & 3);
            var blocks = extra.Blocks(2).ToLookup(static block => block.Key, static block => block.Data);
            string name = blocks[s_unicode].Select(block => (littleEndian ? Encoding.Unicode : Encoding.BigEndianUnicode)
                .GetString(block.Take(checked(block.Word<int>() * sizeof(char))).Span).TrimEnd('\0')).LastOrDefault(legacy);
            (uint section, uint blend) = blocks[s_section].Select(block =>
                (block.Word<uint>(), block._remaining.Length >= 8 ? block.Key() : mode)).LastOrDefault((0u, mode));
            return new LayerHeader(name, section, blend, flags[0] / (float)byte.MaxValue, (flags[2] & 2) is 0, window, coverage, channels);
        }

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

        public void CopyTo(OutputDepth depth, int component, PixelExtent size, Vector4[] pixels, CancellationToken token) {
            ushort compression = Word<ushort>();
            int length = checked(size.Width * depth.SampleBytes);
            using MemoryOwner<byte> row = MemoryOwner<byte>.Allocate(length);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(size.Width);
            using MemoryOwner<byte> planes = MemoryOwner<byte>.Allocate(compression is 3 && depth == OutputDepth.Float32 ? length : 0);
            using Stream data = compression switch {
                0 => _remaining.AsStream(),
                1 => Stream.Null,
                2 or 3 => new ZLibStream(_remaining.AsStream(), CompressionMode.Decompress),
                _ => throw new NotSupportedException(FormattableString.Invariant($"Channel compression {compression}")),
            };
            LayerData runs = Slice(compression is 1 ? checked(size.Height * sizeof(ushort)) : 0);
            Action read = compression switch {
                1 => () => Slice(runs.Word<ushort>()).Unpack(row.Memory),
                3 when depth == OutputDepth.Float32 => () => {
                    data.ReadExactly(planes.Span);
                    Accumulate<byte>(planes.Memory);
                    Range(0, sizeof(float)).Iter(lane => planes.Span.Slice(lane * size.Width, size.Width)
                        .CopyTo(row.Span.AsSpan2D(size.Width, sizeof(float)).GetColumn(lane)));
                },
                _ => () => data.ReadExactly(row.Span),
            };
            Action decode = depth.Bits switch {
                8 => () => Integers<byte>(byte.MaxValue),
                16 => () => Integers<ushort>(ushort.MaxValue),
                _ => () => MemoryMarshal.Cast<byte, float>(row.Span).CopyTo(samples.Span),
            };
            Range(0, size.Height).Iter(y => {
                token.ThrowIfCancellationRequested();
                read();
                depth.ToBigEndian(row.Span);
                decode();
                samples.Span.CopyTo(MemoryMarshal.Cast<Vector4, float>(pixels.AsSpan(y * size.Width, size.Width)).AsSpan2D(size.Width, 4).GetColumn(component));
            });
            ArgumentOutOfRangeException.ThrowIfNotEqual(compression is 1 ? _remaining.Length : data.ReadByte() + 1, 0);

            void Integers<T>(float maximum) where T : unmanaged, IBinaryInteger<T> {
                Accumulate<T>(compression is 3 ? row.Memory : default);
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(row.Span), samples.Span);
                TensorPrimitives.Divide(samples.Span, maximum, samples.Span);
            }
        }

        private static void Accumulate<T>(Memory<byte> bytes) where T : unmanaged, IBinaryInteger<T>
            => Range(1, int.Max(0, bytes.Length / Unsafe.SizeOf<T>() - 1)).Iter(at => {
                Span<T> row = MemoryMarshal.Cast<byte, T>(bytes.Span);
                row[at] += row[at - 1];
            });

        private void Unpack(Memory<byte> row) {
            using Stream destination = row.AsStream();
            toSeq(Range(0, _remaining.Length)).TakeWhile(_ => !_remaining.IsEmpty).Iter(_ => {
                sbyte run = Word<sbyte>();
                switch (run) {
                    case >= 0:
                        destination.Write(Take(run + 1).Span);
                        break;
                    case > sbyte.MinValue:
                        int length = 1 - run;
                        row.Span.Slice((int)destination.Position, length).Fill(Word<byte>());
                        destination.Position += length;
                        break;
                }
            });
            ArgumentOutOfRangeException.ThrowIfNotEqual(destination.Position, destination.Length);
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

                Fin<Option<BlendingMode>> Blend() => Mode == s_pass ? Option<BlendingMode>.None : s_modes.TryGetValue(Mode, out BlendingMode? mode)
                    ? Some(mode) : Fault.Of(ImagingReason.Unsupported, (Name, Mode));

                Fin<PixelFrame> Pixels(Rectangle bounds, PixelContent content, Seq<(short Id, int Component)> lanes)
                    => PixelExtent.Validated(int.Max(1, bounds.Width), int.Max(1, bounds.Height)).Map(size => {
                        Vector4[] pixels = new Vector4[size.Width * size.Height];
                        Span<Vector4> opaque = bounds.Width > 0 && bounds.Height > 0 && content is PixelContent.Colors && !channels.ContainsKey(-1) ? pixels : [];
                        opaque.Fill(Vector4.UnitW);
                        _ = lanes.Filter(lane => bounds.Width > 0 && bounds.Height > 0 && channels.ContainsKey(lane.Id))
                            .Iter(lane => channels[lane.Id].CopyTo(depth, lane.Component, size, pixels, token));
                        return new PixelFrame(bounds.Location, size, merged.Extent, content, pixels);
                    });
            });
    }

    // --- [COMPOSITION]

    public static IO<ImageFile.Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render)
        => from keys in IO.lift(Keys.TryGetValue(depth, out (uint Layers, uint Transparency) format)
            ? Fin.Succ(format)
            : Fault.Of(ImagingReason.Unsupported, depth))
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
           select new ImageFile.Document((depth, keys.Layers, keys.Transparency), layers, composite.As(composite.Content.Encoded(canvas.Encoding)));

    public static IO<Unit> Written(ImageFile.Document file, FileMetadata metadata, Stream stream)
        => from block in IO.lift(Fin<byte[]> (environment) => SourceData(file, environment.Token))
           from fields in IO.lift(TiffFiles.RgbFields(file.Merged.Content.Encoding, metadata))
           from written in TiffFiles.Strips(stream, file.Merged, file.Depth, 4, Compression.ADOBE_DEFLATE, metadata, fields.Add((ImageSourceData, [block.Length, block])), s_sourceField)
           select written;

    private static int Counted(Seq<DocumentLayer> layers)
        => layers.Sum(static layer => layer switch { DocumentLayer.Raster => 1, DocumentLayer.Folder folder => 2 + Counted(folder.Children) });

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
        Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> records = Records(
                file.Layers,
                Rasters(file.Layers).AsEnumerable().Distinct<DocumentLayer>(ReferenceEqualityComparer.Instance).Cast<DocumentLayer.Raster>()
                    .SelectMany(static raster => {
                        PixelFrame frame = raster.Frame.Straight;
                        return s_colorChannels.Map(channel => (Layer: raster, Frame: frame, channel.Id, channel.Component))
                            + raster.Mask.Map(mask => (Layer: raster, Frame: mask, Id: MaskChannel, Component: 3)).ToSeq();
                    })
                    .AsParallel().AsOrdered().Select(plane => (plane.Layer, plane.Id, plane.Frame.Window, Data: Encoded(file.Depth, plane.Frame, plane.Component, token))).AsSequential()
                    .ToLookup(static coded => coded.Layer, static coded => (coded.Id, coded.Window, coded.Data), (IEqualityComparer<DocumentLayer>)ReferenceEqualityComparer.Instance))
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
            writer.Write(file.Format.Transparency);
            writer.Write(0u);
            writer.Write(s_signature);
            writer.Write(file.Format.Layers);
            writer.Write((uint)layered);
            writer.Write((short)-records.Count);
            _ = parts.Iter(void (ReadOnlyMemory<byte> part) => stream.Write(part.Span));
            return block;
        }
    }

    private static Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> Records(Seq<DocumentLayer> held, ILookup<DocumentLayer, (short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> channels)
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
            .. Words(s_signature, s_unicode, (uint)((sizeof(uint) + unicode.Length + 3) & ~3), (uint)name.Length), .. unicode, .. new byte[-unicode.Length & 3],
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
