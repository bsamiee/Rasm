using System.Buffers;
using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using TinyEXR;
using TinyEXR.IO;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrChannels {
    public static readonly ExrChannels Rgb = new(["R", "G", "B"], primary: true);
    public static readonly ExrChannels Rgba = new(["R", "G", "B", "A"], primary: true);
    public static readonly ExrChannels Z = new(["Z"], primary: false);
    public static readonly ExrChannels Xyz = new(["X", "Y", "Z"], primary: false);
    public static readonly ExrChannels V = new(["V"], primary: false);

    internal Seq<string> Names { get; }
    internal bool Primary { get; }
}

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull;

public sealed class ChannelNaming(string beautyLayer, string depthLayer, string positionLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public ExrLayer<PixelFrame> Beauty(PixelFrame beauty, bool alpha) => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public ExrLayer<PixelPass> Depth(PixelPass distance) => new(depthLayer, distance, ExrChannels.Z);

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera)
        => new(positionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<PixelPass> Normals(string name, PixelPass normals, Option<Camera> view)
        => new(name, new PixelPass.Point(normals, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp))), ExrChannels.Xyz);
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrCompression {
    public static readonly ExrCompression Uncompressed = new("none", Compression.None);
    public static readonly ExrCompression Rle = new("rle", Compression.RLE);
    public static readonly ExrCompression Zips = new("zips", Compression.ZIPS);
    public static readonly ExrCompression Zip = new("zip", Compression.ZIP);
    public static readonly ExrCompression Piz = new("piz", Compression.PIZ);
    public static readonly ExrCompression Pxr24 = new("pxr24", Compression.PXR24);
    public static readonly ExrCompression B44 = new("b44", Compression.B44);
    public static readonly ExrCompression B44A = new("b44a", Compression.B44A);
    public static readonly ExrCompression Htj2k256 = new("htj2k256", Compression.HTJ2K256);
    public static readonly ExrCompression Htj2k32 = new("htj2k32", Compression.HTJ2K32);

    internal Compression Method { get; }
}

public abstract partial record ImageFile {

    // --- [MATTES]

    public static Fin<PixelPass> Matte(PixelPass ids, Map<ushort, Vector3> colors)
        => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(PixelPass (size) => new PixelPass.Positional(ids, new PositionalOperation.Matte(
            PixelPass.Of(new PixelFrame(default, size, size, new PixelContent.Values(), block => {
                Vector4[] table = new Vector4[size.Width * size.Height];
                _ = colors.Pairs.Iter(entry => table[entry.Key] = new Vector4(entry.Value, 1f));
                table.CopyTo(MemoryMarshal.Cast<float, Vector4>(block));
            })))));

    // --- [CASES]

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, bool Multipart) : ImageFile {
        private static readonly WriterLimits s_limits = new(
            maximumParts: int.MaxValue, maximumChannelsPerPart: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumHeaderByteCount: long.MaxValue,
            maximumBlocksPerPart: int.MaxValue, maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue,
            maximumUncompressedBlockByteCount: int.MaxValue, maximumEncodedBlockByteCount: int.MaxValue);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => from canvas in IO.lift(
                   from floating in Fault.Unless(Depth.Levels.IsNone, ImagingReason.Unsupported, Depth)
                   from held in Canvas(Layers.Map(static layer => layer.Pixels), windowed: !Multipart)
                   from linear in Fault.Unless(held.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, held.Encoding)
                   select held)
               let parts = Multipart ? Layers.Map(static layer => Seq(layer)) : Seq(Layers)
               from headers in IO.lift(parts.Traverse(part => Described(part, canvas, metadata)).As())
               let lane = Lane(headers)
               from written in lane.Bind(first => {
                   (int Part, int Block)[] blocks = [.. headers.Map(static (_, part) => part).AsEnumerable().SelectMany(part => Enumerable.Range(0, first.Writer.GetNumBlocks(part)).Select(block => (part, block)))];
                   long start = stream.Position;
                   byte[] prefix = first.Written.ToArray();
                   byte[] offsets = new byte[sizeof(ulong) * blocks.Length];
                   return from opened in Sent(stream, prefix)
                          from stored in Kernels.Ordered(
                              blocks.Length,
                              lane,
                              (index, held) => {
                                  (int part, int block) = blocks[index];
                                  Box2i region = held.Writer.GetBlockInfo(part, block).Region;
                                  held.Encode(writer => writer.WriteScanlineBlock(part, region.MinY, Buffers(parts[part], region)));
                              },
                              async (index, held, token) => {
                                  BinaryPrimitives.WriteUInt64LittleEndian(offsets.AsSpan(sizeof(ulong) * index), (ulong)(stream.Position - start));
                                  await stream.WriteAsync(held.Written, token).ConfigureAwait(false);
                                  return held.Outcome;
                              })
                          let end = stream.Position
                          from seeked in IO.lift(() => stream.Seek(start + prefix.Length - offsets.Length, SeekOrigin.Begin))
                          from tabled in Sent(stream, offsets)
                          from restored in IO.lift(() => stream.Seek(end, SeekOrigin.Begin))
                          select unit;
               }).Bracket()
               select written;

        private static IO<Unit> Sent(Stream stream, byte[] data) => IO.liftVAsync(async environment => {
            await stream.WriteAsync(data, environment.Token).ConfigureAwait(false);
            return unit;
        });

        private IO<ExrLane> Lane(Seq<Header> headers)
            => from lane in use(() => new ExrLane(new WriterOptions(s_limits, forceMultipart: Multipart)))
               from begun in IO.lift(() => headers.Iter(header => ignore(lane.Writer.AddPart(header))))
                   .Catch(static error => error.HasException<ArgumentException>(), error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, headers.Map(static header => header.Name), inner: error)))
               from prefixed in IO.lift(() => {
                   lane.Encode(static writer => writer.Begin());
                   return lane.Outcome;
               })
               select lane;

        private static bool Colored(ExrLayer<PixelFrame> layer) => layer is { Channels.Primary: true, Pixels.Content: PixelContent.Colors };

        private Fin<Header> Described(Seq<ExrLayer<PixelFrame>> layers, (PixelFrame Frame, Option<ColorEncoding> Encoding) canvas, FileMetadata metadata) {
            Rectangle window = layers[0].Pixels.Window;
            bool colored = layers.Exists(Colored);
            Seq<(string Name, string Text)> text = [
                ("capDate", metadata.Stamp),
                ("Software", metadata.Software),
                .. (colored ? canvas.Encoding.Bind(static encoding => encoding.Gamut.InteropId) : InteropData).Map(static id => (InteropId, id)).ToSeq(),
                .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
            ];
            return Fault.Unless(!colored || layers.ForAll(static layer => !layer.Channels.Primary || Colored(layer)), ImagingReason.Mismatch, layers.Map(static layer => (layer.Name, layer.Pixels.Content)))
                .Map(_ => new Header(
                    PartType.Scanline,
                    new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                    layers.Bind(layer => {
                        (Seq<string> Names, OutputDepth Depth, PixelType Type) stored = Stored(layer);
                        return stored.Names.Map(name => new Channel(name, stored.Type));
                    }),
                    compression: Codec == ExrCompression.Pxr24 && !layers.ForAll(Colored) ? Compression.ZIP : Codec.Method,
                    displayWindow: new Box2i(0, 0, canvas.Frame.Extent.Width - 1, canvas.Frame.Extent.Height - 1),
                    name: (Multipart ? layers[0].Name : None).Fold<string?>(state: null, static (_, name) => name),
                    chromaticities: canvas.Encoding.Map(static encoding => encoding.Gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
                        (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                        (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                    attributes: text.Map(static attribute => new HeaderAttribute(attribute.Name, "string", Encoding.UTF8.GetBytes(attribute.Text))))
                    .WithFloatAttribute("utcOffset", (float)-metadata.Created.Offset.TotalSeconds)
                    .WithFloatAttribute("xDensity", (float)metadata.Density));
        }

        private (Seq<string> Names, OutputDepth Depth, PixelType Type) Stored(ExrLayer<PixelFrame> layer)
            => (layer.Channels.Names.Map(channel => layer.Name.Match(Some: name => $"{name}.{channel}", None: () => channel)),
                Colored(layer) ? Depth : OutputDepth.Float32,
                Colored(layer) && Depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float);

        private ChannelBuffer[] Buffers(Seq<ExrLayer<PixelFrame>> layers, Box2i region) => [.. layers.AsEnumerable().SelectMany(layer => Buffers(layer, region))];

        private ChannelBuffer[] Buffers(ExrLayer<PixelFrame> layer, Box2i region) {
            (Seq<string> names, OutputDepth depth, PixelType type) = Stored(layer);
            int count = layer.Pixels.Size.Width * (int)region.Height;
            using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(count);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(count * depth.SampleBytes);
            (layer.Channels.Primary ? layer.Pixels.Content : new PixelContent.Values()).To(AlphaConvention.Associated)(
                MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block).Slice(layer.Pixels.Size.Width * (region.MinY - layer.Pixels.Origin.Y), count), pixels.Span);
            return [.. names.Map((name, component) => {
                MemoryMarshal.Cast<Vector4, float>(pixels.Span).AsSpan2D(count, 4).GetColumn(component).CopyTo(samples.Span);
                depth.Encode(samples.Span, encoded.Span);
                depth.ToLittleEndian(encoded.Span);
                return new ChannelBuffer(name, type, encoded.Span);
            })];
        }
    }

    // --- [READING]

    private const string InteropId = "colorInteropID";
    private const string InteropData = "data";
    private static readonly ReaderOptions s_whole = new(new ReaderLimits(
        maximumHeaderByteCount: long.MaxValue, maximumParts: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumTotalAttributes: int.MaxValue,
        maximumChannelsPerPart: int.MaxValue, maximumAttributeByteCount: int.MaxValue, maximumTotalAttributeByteCount: long.MaxValue, maximumBlocksPerPart: int.MaxValue,
        maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue, maximumCompressedBlockByteCount: int.MaxValue,
        maximumUncompressedBlockByteCount: int.MaxValue, maximumMaterializedByteCount: long.MaxValue, maximumDeepSampleCount: long.MaxValue));

    private static bool Claimed(Stream stream) {
        Span<byte> magic = stackalloc byte[sizeof(uint)];
        int count = stream.ReadAtLeast(magic, magic.Length, throwOnEndOfStream: false);
        stream.Position = 0;
        return ExrFile.IsExr(magic[..count]);
    }

    private static IO<PixelFrame> Loaded(Stream stream, string path, Option<string> layer)
        => (from source in use(() => new StreamDataSource(stream, leaveOpen: true))
            from reader in use(() => ExrReader.OpenAsyncSource(source, s_whole))
            from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
            from chosen in IO.lift(Opened(parsed).Bind(_ => Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer)))
            let data = chosen.Header.DataWindow
            let display = chosen.Header.DisplayWindow
            from extent in IO.lift(Extent(display))
            from size in IO.lift(Extent(data))
            from frame in PixelFrame.Filled(
                new Point(int.CreateSaturating((long)data.MinX - display.MinX), int.CreateSaturating((long)data.MinY - display.MinY)), size, extent, ContentOf(chosen.Header, chosen.Layout),
                canvas => Painted(reader, path, chosen, canvas))
            select frame).Bracket();

    private static Fin<PixelExtent> Extent(Box2i window) => PixelExtent.Validated(int.CreateSaturating(window.Width), int.CreateSaturating(window.Height));

    private static IO<Unit> Painted(ExrReader reader, string path, (int Index, Header Header, ExrLayout Layout) chosen, Memory2D<Vector4> canvas)
        => Kernels.Banded(
            Reads(reader, chosen.Index, chosen.Layout.Channels.Exists(static held => held.Kept is not { XSampling: 1, YSampling: 1 })),
            use(() => ExrReader.OpenSource(new StreamDataSource(File.OpenRead(path)), new ReaderOptions(s_whole.Limits, leaveOpen: false)))
                .Bind(static opened => IO.lift(Opened(opened.ParseHeader()).Map(_ => opened))),
            (opened, read) => {
                ReaderResult<Part> result = read(opened);
                return Opened(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status))).Map(part => Painted(part, chosen.Layout, canvas));
            });

    private static Fin<Unit> Opened(ReaderResult result)
        => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Header Header, ExrLayout Layout)> Chosen(Seq<Header> headers, Option<string> layer) {
        Seq<(Option<string> Prefix, int Index, Header Header, ExrLayout Layout)> held = headers.Map(static (header, index) => (Index: index, Header: header))
            .Bind(static part => toSeq(part.Header.Channels.ToLookup(static channel => channel.Name.LastIndexOf('.') is > 0 and var dot ? Some(channel.Name[..dot]) : None).OrderBy(static group => group.Key.IsSome))
                .Choose(group => ExrLayout.Of(toSeq(group.Select(static channel => (channel.Name[(channel.Name.LastIndexOf('.') + 1)..], channel))).Strict()).Map(layout => (group.Key, part.Index, part.Header, layout))))
            .Strict();
        Seq<(Option<string> Prefix, int Index, Header Header, ExrLayout Layout)> answering = layer.Match(
            Some: name => held.Filter(row => row.Prefix == Some(name)) + held.Filter(row => row.Prefix != Some(name) && string.Equals(row.Header.Name, name, StringComparison.Ordinal)),
            None: () => held);
        return answering.Find(static row => !row.Header.IsDeep).Map(static row => (row.Index, row.Header, row.Layout))
            .ToFin(answering.Head.Match(Some: static row => Fault.Of(ImagingReason.Unsupported, row.Header.Name), None: () => Fault.Of(ImagingReason.NoSamples, layer)));
    }

    private static PixelContent ContentOf(Header header, ExrLayout layout)
        => layout.Color && InteropOf(header) != InteropData
            ? new PixelContent.Colors(AlphaConvention.Associated, GamutOf(header).Map(static gamut => new ColorEncoding(gamut, new Transfer.Linear())))
            : new PixelContent.Values();

    private static Option<Gamut> GamutOf(Header header)
        => toSeq(header.Attributes).Find(static attribute => attribute is { Name: "acesImageContainerFlag" }).Bind(static _ => Gamut.OfInterop("lin_ap0_scene"))
            | InteropOf(header).Bind(Gamut.OfInterop)
            | Optional(header.Chromaticities).Match(
                Some: static stated => Gamut.Of(
                    new(stated.RedX, stated.RedY), new(stated.GreenX, stated.GreenY), new(stated.BlueX, stated.BlueY), new WhitePoint(stated.WhiteX, stated.WhiteY)).ToOption(),
                None: static () => Some(Gamut.StandardRgb));

    private static Func<ExrReader, ReaderResult<Part>>[] Reads(ExrReader parsed, int part, bool whole) {
        (Header header, int rows) = (parsed.GetHeader(part), int.Max(32, (int)parsed.GetBlockInfo(part, 0).Region.Height));
        return (whole, header.IsTiled) switch {
            (true, _) => [reader => reader.ReadPart(part)],
            (false, true) => [.. Enumerable.Range(0, parsed.GetNumBlocks(part)).Select(index => parsed.GetBlockInfo(part, index)).Where(static block => block is { LevelX: 0, LevelY: 0 })
                .Select(Func<ExrReader, ReaderResult<Part>> (block) => reader => reader.ReadTile(part, block.TileX, block.TileY))],
            (false, false) => [.. Enumerable.Sequence((long)header.DataWindow.MinY, header.DataWindow.MaxY, rows)
                .Select(Func<ExrReader, ReaderResult<Part>> (top) => reader => reader.ReadScanlines(part, (int)top, (int)long.Min(rows, header.DataWindow.MaxY - top + 1)))],
        };
    }

    private static Unit Painted(Part part, ExrLayout layout, Memory2D<Vector4> canvas) {
        (PartLevel level, Box2i data) = (part.GetLevel(0, 0), part.Header.DataWindow);
        Part kept = new(
            new Header(PartType.Scanline, level.Region, layout.Channels.Map(static held => held.Kept), chromaticities: part.Header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, layout.Channels.Map(held => new ChannelBuffer(held.Kept.Name, held.Kept.PixelType, held.Samples(level))))],
            isComplete: true);
        InterleavedFloatImage samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept);
        MemoryMarshal.Cast<float, Vector4>(samples.Data).AsSpan2D(samples.Height, samples.Width)
            .CopyTo(canvas.Span.Slice((int)((long)level.Region.MinY - data.MinY), (int)((long)level.Region.MinX - data.MinX), samples.Height, samples.Width));
        return unit;
    }

    private static Option<string> InteropOf(Header header)
        => toSeq(header.Attributes).Find(static attribute => attribute is { Name: InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data));
}

internal sealed record ExrLayout(Seq<(Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples)> Channels, bool Color) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static Option<ExrLayout> Of(Seq<(string Name, Channel Channel)> channels)
        => channels.Map(static held => held.Name).ToFrozenSet(StringComparer.Ordinal) switch {
            var names when names.IsSupersetOf(["Y", "RY", "BY"]) && !names.Overlaps(["R", "G", "B"]) => new ExrLayout(channels.Map(static held => Renamed(held.Name, held.Channel)), Color: true),
            _ => toSeq(channels.Choose(static held => s_roles.TryGetValue(held.Name, out (int Family, int Component) role) ? Some((role.Family, role.Component, held.Channel)) : None)
                .OrderBy(static row => row.Family).DistinctBy(static row => row.Component)) switch {
                    [] => None,
                    var filled => Placed(filled.Strict(), filled.Filter(static row => row.Component < 3) switch { [var lone] => Some(lone.Channel), _ => None }),
                },
        };

    private static ExrLayout Placed(Seq<(int Family, int Component, Channel Channel)> filled, Option<Channel> lone)
        => new(
            Seq(0, 1, 2, 3).Map(component => (filled.Find(row => row.Component == component).Map(static row => row.Channel) | lone.Filter(_ => component < 3)).Match(
                Some: channel => Renamed(component.ToString(CultureInfo.InvariantCulture), channel),
                None: () => Constant(component.ToString(CultureInfo.InvariantCulture), component is 3 ? Half.One : Half.Zero))).Strict(),
            filled.Exists(static row => row is { Family: 0, Component: < 3 }) || lone.Exists(static channel => channel.Name.EndsWith('Y')));

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Renamed(string name, Channel channel)
        => (new Channel(name, channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear), level => level.GetChannel(channel.Name).Data);

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Constant(string name, Half value)
        => (new Channel(name, PixelType.Half), level => MemoryMarshal.AsBytes(Enumerable.Repeat(value, (int)(level.Width * level.Height)).ToArray().AsSpan()));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ExrLane : ISeekableDataSink {
    private readonly ArrayPoolBufferWriter<byte> _bytes = new();

    public ExrLane(WriterOptions options) => Writer = ExrWriter.OpenSink(this, options);

    public ExrWriter Writer { get; }
    public ReadOnlyMemory<byte> Written => _bytes.WrittenMemory;
    public Fin<Unit> Outcome { get; private set; } = unit;
    public long Position { get; private set; }

    public void Encode(Func<ExrWriter, WriterResult> step) {
        _bytes.Clear();
        Outcome = step(Writer) switch {
            { IsSuccess: true } => unit,
            var result => Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New)),
        };
    }

    public DataTransferResult Write(ReadOnlySpan<byte> source) {
        _bytes.Write(source);
        Position += source.Length;
        return DataTransferResult.Success(source.Length);
    }

    public DataTransferResult Seek(long offset) {
        Position = offset;
        return DataTransferResult.Success(0L);
    }

    public DataTransferResult Flush() => DataTransferResult.Success(0L);

    public void Dispose() {
        Writer.Dispose();
        _bytes.Dispose();
    }
}
