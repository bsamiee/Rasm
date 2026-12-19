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
    internal const string Opacity = "opacity";

    public static readonly ExrChannels Rgb = new(["R", "G", "B"], Some(AlphaConvention.Associated));
    public static readonly ExrChannels Rgba = new(["R", "G", "B", "A"], Some(AlphaConvention.Associated));
    public static readonly ExrChannels RgbOpacity = new(["R", "G", "B", Opacity], Some(AlphaConvention.Straight));
    public static readonly ExrChannels Z = new(["Z"], None);
    public static readonly ExrChannels Xyz = new(["X", "Y", "Z"], None);
    public static readonly ExrChannels Xyzw = new(["X", "Y", "Z", "W"], None);
    public static readonly ExrChannels V = new(["V"], None);

    internal Seq<string> Names { get; }
    internal Option<AlphaConvention> Alpha { get; }
}

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull;

public sealed record ExrPlane(int Part, Option<string> PartName, Option<string> Layer, Seq<string> Channels, bool Deep, PixelContent Content) {
    public Option<PixelExtent> DisplayExtent { get; init; }
}

public sealed class ChannelNaming(string beautyLayer, string depthLayer, string positionLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public ExrLayer<PixelFrame> Beauty(PixelFrame beauty, bool alpha) => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public ExrLayer<PixelPass> Depth(PixelPass distance) => new(depthLayer, distance, ExrChannels.Z);

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera)
        => new(positionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<PixelPass> Normals(string name, PixelPass normals, Option<Camera> view)
        => new(name, new PixelPass.Point(normals, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes)
            .IfNone(fromZUp))), ExrChannels.Xyz);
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

internal sealed record ExrLayout(Seq<(Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples)> Channels, Option<AlphaConvention> Alpha) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1), (ExrChannels.Opacity, 3, 3),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static Option<ExrLayout> Of(Seq<(string Name, Channel Channel)> channels)
        => channels.Map(static held => held.Name).ToFrozenSet(StringComparer.Ordinal) switch {
            var names when names.IsSupersetOf(["Y", "RY", "BY"]) && !names.Overlaps(["R", "G", "B"])
                => new ExrLayout(channels.Map(static held => Renamed(held.Name, held.Channel)), Some(AlphaConvention.Associated)),
            _ => toSeq(channels.Choose(static held => s_roles.TryGetValue(held.Name, out (int Family, int Component) role)
                    ? Some((role.Family, role.Component, held.Channel))
                    : None)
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
            filled.Exists(static row => row is { Family: 0, Component: < 3 }) || (filled.Count is 1 && lone.Exists(static channel => channel.Name.EndsWith('Y')))
                ? Some(filled.Exists(static row => row.Family is 3) ? AlphaConvention.Straight : AlphaConvention.Associated)
                : None);

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Renamed(string name, Channel channel)
        => (new Channel(name, channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear), level => level.GetChannel(channel.Name).Data);

    internal static ExrLayout Scalar(Channel channel)
        => new(Seq(Renamed("0", channel), Renamed("1", channel), Renamed("2", channel), Constant("3", Half.One)), None);

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Constant(string name, Half value)
        => (new Channel(name, PixelType.Half), level => {
            Half[] fill = GC.AllocateUninitializedArray<Half>(checked((int)(level.Width * level.Height)));
            fill.AsSpan().Fill(value);
            return MemoryMarshal.AsBytes(fill.AsSpan());
        }
    );
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ExrLane : ISeekableDataSink {
    private readonly ArrayPoolBufferWriter<byte> _bytes = new();

    public ExrLane(WriterOptions options) => Writer = ExrWriter.OpenSink(this, options);

    public ExrWriter Writer { get; }
    public ReadOnlyMemory<byte> Written => _bytes.WrittenMemory;
    public Fin<Unit> Outcome { get; private set; } = unit;
    public long Position { get; private set; }

    public Fin<Unit> Encode(Func<ExrWriter, WriterResult> step) {
        _bytes.Clear();
        return Outcome = step(Writer) switch {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class OpenExr {

    // --- [WRITING]

    private static readonly WriterLimits s_limits = new(
        maximumParts: int.MaxValue, maximumChannelsPerPart: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumHeaderByteCount: long.MaxValue,
        maximumBlocksPerPart: int.MaxValue, maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue,
        maximumUncompressedBlockByteCount: int.MaxValue, maximumEncodedBlockByteCount: int.MaxValue);

    public static IO<Unit> Written(ImageFile.Exr file, FileMetadata metadata, Stream stream)
        => from canvas in IO.lift(
               from floating in Fault.Unless(ImageFile.Exr.Depths.Exists(depth => depth == file.Depth), ImagingReason.Unsupported, file.Depth)
               from held in ImageFile.Canvas(file.Layers.Map(static layer => layer.Pixels))
               from aligned in Fault.Unless(file.Multipart || file.Layers.ForAll(layer => layer.Pixels.Window == held.Frame.Window),
                   ImagingReason.Mismatch, file.Layers.Map(static layer => layer.Pixels.Window))
               from linear in Fault.Unless(held.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, held.Encoding)
               select held)
           let parts = file.Multipart ? file.Layers.Map(static layer => Seq(layer)) : Seq(file.Layers)
           from headers in IO.lift(parts.Traverse(part => Described(file, part, canvas, metadata)).As())
           let lane = Lane(file, headers)
           from written in lane.Bind(first => Stored(file, parts, headers, lane, first, stream)).Bracket()
           select written;

    private static IO<Unit> Stored(ImageFile.Exr file, Seq<Seq<ExrLayer<PixelFrame>>> parts, Seq<Header> headers, IO<ExrLane> lane, ExrLane first, Stream stream) {
        (int Part, int Block)[] blocks = [.. headers.Map(static (_, part) => part).AsEnumerable()
            .SelectMany(part => Enumerable.Range(0, first.Writer.GetNumBlocks(part)).Select(block => (part, block)))];
        long start = stream.Position;
        byte[] prefix = first.Written.ToArray();
        byte[] offsets = new byte[sizeof(ulong) * blocks.Length];
        return from opened in ImageFile.Sent(stream, prefix)
               from stored in Kernels.Ordered(
                   blocks.Length,
                   lane,
                   (index, held) => {
                       (int part, int block) = blocks[index];
                       Box2i region = held.Writer.GetBlockInfo(part, block).Region;
                       _ = held.Encode(writer => writer.WriteScanlineBlock(part, region.MinY, Buffers(file, parts[part], region)));
                   },
                   async (index, held, token) => {
                       BinaryPrimitives.WriteUInt64LittleEndian(offsets.AsSpan(sizeof(ulong) * index), (ulong)(stream.Position - start));
                       return await held.Outcome.Match(
                           Succ: async _ => {
                               await stream.WriteAsync(held.Written, token).ConfigureAwait(false);
                               return Fin.Succ(unit);
                           },
                           Fail: static error => Task.FromResult(Fin.Fail<Unit>(error))).ConfigureAwait(false);
                   })
               let end = stream.Position
               from seeked in IO.lift(() => stream.Seek(start + prefix.Length - offsets.Length, SeekOrigin.Begin))
               from tabled in ImageFile.Sent(stream, offsets)
               from restored in IO.lift(() => stream.Seek(end, SeekOrigin.Begin))
               select unit;
    }

    private static IO<ExrLane> Lane(ImageFile.Exr file, Seq<Header> headers)
        => from lane in use(() => new ExrLane(new WriterOptions(s_limits, forceMultipart: file.Multipart)))
           from begun in IO.lift(() => headers.Iter(header => ignore(lane.Writer.AddPart(header))))
               .Catch(static error => error.HasException<ArgumentException>(),
                   error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, headers.Map(static header => header.Name), inner: error)))
           from prefixed in IO.lift(() => lane.Encode(static writer => writer.Begin()))
           select lane;

    private static bool Colored(ExrLayer<PixelFrame> layer) => layer is { Channels.Alpha.IsSome: true, Pixels.Content: PixelContent.Colors };

    private static Fin<Header> Described(ImageFile.Exr file, Seq<ExrLayer<PixelFrame>> layers, (PixelFrame Frame, Option<ColorEncoding> Encoding) canvas, FileMetadata metadata) {
        Rectangle window = layers[0].Pixels.Window;
        bool colored = layers.Exists(Colored);
        Seq<(string Name, string Text)> text = [
            .. metadata.Stamp.Map(static stamp => (CapDate, stamp)).ToSeq(),
            .. metadata.Software.Map(static software => (Software, software)).ToSeq(),
            .. (colored ? canvas.Encoding.Bind(static encoding => encoding.Gamut.InteropId) : InteropData).Map(static id => (InteropId, id)).ToSeq(),
            .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
        ];
        return from matched in Fault.Unless(!colored || layers.ForAll(static layer => layer.Channels.Alpha.IsNone || Colored(layer)), ImagingReason.Mismatch,
                   layers.Map(static layer => (layer.Name, layer.Pixels.Content)))
               from header in Try.lift(() => new Header(
                    PartType.Scanline,
                    new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                    layers.Map(layer => Stored(file, layer)).Bind(static stored => stored.Names.Map(name => new Channel(name, stored.Type))),
                    compression: file.Codec == ExrCompression.Pxr24 && !layers.ForAll(Colored) ? Compression.ZIP : file.Codec.Method,
                    displayWindow: new Box2i(0, 0, canvas.Frame.Extent.Width - 1, canvas.Frame.Extent.Height - 1),
                    name: (file.Multipart ? layers[0].Name : None).Fold<string?>(state: null, static (_, name) => name),
                    chromaticities: canvas.Encoding.Map(static encoding => encoding.Gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
                        (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                        (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                    attributes: text.Map(static attribute => new HeaderAttribute(attribute.Name, "string", Encoding.UTF8.GetBytes(attribute.Text))))).Run()
                   .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(ImagingReason.Refused, metadata.Fields, inner: error) : error)
               from admitted in Fault.Unless(metadata.Fields.ToSeq().ForAll(field => field.Key is not (CapDate or Software or InteropId or UtcOffset or XDensity)
                       && Try.lift(() => header.WithIntAttribute(field.Key, default)).Run().IsSucc),
                   ImagingReason.Refused, metadata.Fields)
               select (metadata.Created.Map(static created => (Name: UtcOffset, Value: (float)-created.Offset.TotalSeconds)).ToSeq()
                       + metadata.Density.Map(static density => (Name: XDensity, Value: (float)density)).ToSeq())
                   .Fold(header, static (held, attribute) => held.WithFloatAttribute(attribute.Name, attribute.Value));
    }

    private static (Seq<string> Names, OutputDepth Depth, PixelType Type) Stored(ImageFile.Exr file, ExrLayer<PixelFrame> layer) {
        OutputDepth depth = Colored(layer) ? file.Depth : OutputDepth.Float32;
        return (layer.Name.Fold(layer.Channels.Names, static (channels, name) => channels.Map(channel => $"{name}.{channel}")), depth,
            depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float);
    }

    private static ChannelBuffer[] Buffers(ImageFile.Exr file, Seq<ExrLayer<PixelFrame>> layers, Box2i region) => [.. layers.AsEnumerable().SelectMany(layer => Buffers(file, layer, region))];

    private static ChannelBuffer[] Buffers(ImageFile.Exr file, ExrLayer<PixelFrame> layer, Box2i region) {
        (Seq<string> names, OutputDepth depth, PixelType type) = Stored(file, layer);
        int count = layer.Pixels.Size.Width * (int)region.Height;
        int offset = layer.Pixels.Size.Width * (region.MinY - layer.Pixels.Origin.Y);
        Option<AlphaConvention> converted = layer.Channels.Alpha.Filter(alpha => layer.Pixels.Content is PixelContent.Colors colors && colors.Alpha != alpha);
        using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(converted.IsSome ? count : 0);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(count * depth.SampleBytes);
        converted.Iter(alpha => alpha.Convert(MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block).Slice(offset, count), pixels.Span));
        return [.. names.Map((name, component) => {
            ReadOnlySpan<float> block = converted.IsSome ? MemoryMarshal.Cast<Vector4, float>(pixels.Span) : layer.Pixels.Block.Slice(4 * offset, 4 * count);
            block.AsSpan2D(count, 4).GetColumn(component).CopyTo(samples.Span);
            depth.Encode(samples.Span, encoded.Span);
            depth.ToLittleEndian(encoded.Span);
            return new ChannelBuffer(name, type, encoded.Span);
        })];
    }

    // --- [READING]

    private const string InteropId = "colorInteropID";
    private const string InteropData = "data";
    private const string CapDate = "capDate";
    private const string Software = "Software";
    private const string UtcOffset = "utcOffset";
    private const string XDensity = "xDensity";
    private static readonly ReaderOptions s_whole = new(new ReaderLimits(
        maximumHeaderByteCount: long.MaxValue, maximumParts: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumTotalAttributes: int.MaxValue,
        maximumChannelsPerPart: int.MaxValue, maximumAttributeByteCount: int.MaxValue, maximumTotalAttributeByteCount: long.MaxValue, maximumBlocksPerPart: int.MaxValue,
        maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue, maximumCompressedBlockByteCount: int.MaxValue,
        maximumUncompressedBlockByteCount: int.MaxValue, maximumMaterializedByteCount: long.MaxValue, maximumDeepSampleCount: long.MaxValue));

    internal static IO<Seq<string>> Layers(Stream stream)
        => Parsed(stream, static reader => IO.pure(toSeq(Enumerable.Range(0, reader.NumParts).Select(reader.GetHeader)
            .SelectMany(static header => Optional(header.Name).Filter(static name => name.Length > 0).ToSeq()
                + toSeq(header.Channels).Choose(static channel => Named(channel).Prefix))
            .Distinct(StringComparer.Ordinal)).Strict()));

    private static (Option<string> Prefix, string Name, Channel Channel) Named(Channel channel)
        => channel.Name.LastIndexOf('.') is > 0 and var dot
            ? (Some(channel.Name[..dot]), channel.Name[(dot + 1)..], channel)
            : (None, channel.Name, channel);

    internal static IO<Seq<ExrPlane>> Planes(Stream stream)
        => Parsed(stream, static reader => IO.pure(toSeq(Range(0, reader.NumParts)).Bind(index => {
            Header header = reader.GetHeader(index);
            Option<PixelExtent> extent = Extent(header.DisplayWindow).ToOption();
            return Groups(header).Map(group => new ExrPlane(index, PartName(header), group.Layer, group.Channels.Map(static channel => channel.Channel.Name).Strict(),
                header.IsDeep, ExrLayout.Of(group.Channels).Map(layout => ContentOf(header, layout)).IfNone(static () => new PixelContent.Values())) { DisplayExtent = extent });
        }).Strict()));

    private static Option<string> PartName(Header header) => Optional(header.Name).Filter(static name => name.Length > 0);

    private static Seq<(Option<string> Layer, Seq<(string Name, Channel Channel)> Channels)> Groups(Header header)
        => toSeq(header.Channels.Select(Named).GroupBy(static channel => channel.Prefix).OrderBy(static group => group.Key.IsSome)
            .Select(static group => (group.Key, toSeq(group.Select(static channel => (channel.Name, channel.Channel))).Strict())));

    internal static IO<PixelFrame> Loaded(Stream stream, string path, Option<string> layer)
        => Parsed(stream, reader => IO.lift(Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer))
            .Bind(chosen => Decoded(reader, path, chosen.Index, chosen.Header, chosen.Layout)));

    internal static IO<PixelFrame> Loaded(Stream stream, string path, ExrPlane plane, Option<string> channel)
        => Parsed(stream, reader =>
            from present in IO.lift(Fault.Unless(plane.Part >= 0 && plane.Part < reader.NumParts, ImagingReason.NoSamples, plane))
            let header = reader.GetHeader(plane.Part)
            from flat in IO.lift(Fault.Unless(!header.IsDeep, ImagingReason.Unsupported, header.Name))
            from channels in IO.lift(Groups(header).Find(candidate => candidate.Layer == plane.Layer)
                .Map(static candidate => candidate.Channels)
                .ToFin(Fault.Of(ImagingReason.NoSamples, plane)))
            from current in IO.lift(Fault.Unless(PartName(header) == plane.PartName
                && channels.Map(static held => held.Channel.Name).Strict() == plane.Channels, ImagingReason.Mismatch, plane))
            from layout in IO.lift(channel.Match(
                Some: name => channels.Find(held => string.Equals(held.Channel.Name, name, StringComparison.Ordinal)).Map(static held => ExrLayout.Scalar(held.Channel)),
                None: () => ExrLayout.Of(channels) || channels.Head.Map(static held => ExrLayout.Scalar(held.Channel)))
                .ToFin(Fault.Of(ImagingReason.NoSamples, (plane, channel))))
            from frame in Decoded(reader, path, plane.Part, header, layout)
            select frame);

    private static IO<PixelFrame> Decoded(ExrReader reader, string path, int index, Header header, ExrLayout layout)
        => from extent in IO.lift(Extent(header.DisplayWindow))
           from size in IO.lift(Extent(header.DataWindow))
           from frame in PixelFrame.Filled(
               new Point(int.CreateSaturating((long)header.DataWindow.MinX - header.DisplayWindow.MinX),
                   int.CreateSaturating((long)header.DataWindow.MinY - header.DisplayWindow.MinY)),
               size, extent, ContentOf(header, layout), canvas => Painted(reader, path, (index, header, layout), canvas))
           select frame;

    internal static IO<FileMetadata> Described(Stream stream) => Parsed(stream, static reader => IO.pure(Stated(reader.GetHeader(0))));

    private static IO<T> Parsed<T>(Stream stream, Func<ExrReader, IO<T>> read)
        => IO.liftVAsync(async env => {
            StreamDataSource source = new(stream, leaveOpen: true);
            await using (source.ConfigureAwait(false)) {
                ExrReader reader = ExrReader.OpenAsyncSource(source, s_whole);
                await using (reader.ConfigureAwait(false))
                    return await (from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
                                  from opened in IO.lift(Opened(parsed))
                                  from held in read(reader)
                                  select held).RunAsync(env).ConfigureAwait(false);
            }
        });

    private static FileMetadata Stated(Header header) {
        Seq<HeaderAttribute> attributes = toSeq(header.Attributes);
        return new FileMetadata(
            Text(attributes, Software),
            from stamp in Text(attributes, CapDate)
            from offset in header.TryGetFloatAttribute(UtcOffset, out float seconds) && float.Abs(seconds) <= TimeSpan.FromHours(14).TotalSeconds
                ? Some(TimeSpan.FromSeconds(-seconds)) : None
            from created in FileMetadata.Stamped(stamp, offset)
            select created,
            header.TryGetFloatAttribute(XDensity, out float density) ? Some((double)density) : None,
            Map<string, string>().AddOrUpdateRange(attributes
                .Filter(static attribute => attribute.TypeName is "string" && attribute.Name is not (CapDate or Software or InteropId))
                .Map(static attribute => (Key: attribute.Name, Value: Encoding.UTF8.GetString(attribute.Data)))));
    }

    private static Option<string> Text(Seq<HeaderAttribute> attributes, string name)
        => attributes.Find(attribute => attribute.TypeName is "string" && string.Equals(attribute.Name, name, StringComparison.Ordinal))
            .Map(static attribute => Encoding.UTF8.GetString(attribute.Data));

    private static Fin<PixelExtent> Extent(Box2i window) => PixelExtent.Validated(int.CreateSaturating(window.Width), int.CreateSaturating(window.Height));

    private static IO<Unit> Painted(ExrReader reader, string path, (int Index, Header Header, ExrLayout Layout) chosen, Memory2D<Vector4> canvas)
        => Kernels.Banded(
            Reads(reader, chosen.Index, chosen.Layout.Channels.Exists(static held => held.Kept is not { XSampling: 1, YSampling: 1 })),
            use(() => ExrReader.OpenSource(new StreamDataSource(File.OpenRead(path)), new ReaderOptions(s_whole.Limits, leaveOpen: false)))
                .Bind(static opened => IO.lift(Opened(opened.ParseHeader()).Map(_ => opened))),
            (opened, read) => {
                ReaderResult<Part> result = read(opened);
                return Opened(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status)))
                    .Map(part => Painted(part, chosen.Layout, canvas));
            });

    private static Fin<Unit> Opened(ReaderResult result) => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Header Header, ExrLayout Layout)> Chosen(Seq<Header> headers, Option<string> layer)
        => toSeq(headers.Map(static (header, index) => (Index: index, Header: header))
                .Bind(static part => Groups(part.Header)
                    .Choose(group => ExrLayout.Of(group.Channels).Map(layout => (Prefix: group.Layer, part.Index, part.Header, Layout: layout))))
                .Filter(row => layer.ForAll(name => row.Prefix == Some(name) || string.Equals(row.Header.Name, name, StringComparison.Ordinal)))
                .OrderBy(static row => row.Header.IsDeep)
                .ThenBy(row => layer.Exists(name => row.Prefix != Some(name))))
            .Head
            .ToFin(Fault.Of(ImagingReason.NoSamples, layer))
            .Bind(Fin<(int Index, Header Header, ExrLayout Layout)> (row) => row.Header.IsDeep
                ? Fault.Of(ImagingReason.Unsupported, row.Header.Name)
                : (row.Index, row.Header, row.Layout));

    private static PixelContent ContentOf(Header header, ExrLayout layout)
        => layout.Alpha.Filter(_ => InteropOf(header) != InteropData)
            .Match<PixelContent>(alpha => new PixelContent.Colors(alpha, GamutOf(header).Map(static gamut => new ColorEncoding(gamut, new Transfer.Linear()))),
                static () => new PixelContent.Values());

    private static Option<Gamut> GamutOf(Header header)
        => (header.TryGetIntAttribute("acesImageContainerFlag", out int aces) && aces is 1 ? Gamut.OfInterop("lin_ap0_scene") : Option<Gamut>.None)
            | InteropOf(header).Bind(Gamut.OfInterop)
            | Optional(header.Chromaticities).Match(
                Some: static stated => Gamut.Of(
                    new(stated.RedX, stated.RedY), new(stated.GreenX, stated.GreenY), new(stated.BlueX, stated.BlueY), new WhitePoint(stated.WhiteX, stated.WhiteY)).ToOption(),
                None: static () => Some(Gamut.StandardRgb));

    private static Func<ExrReader, ReaderResult<Part>>[] Reads(ExrReader parsed, int part, bool whole)
        => (whole, parsed.GetHeader(part), int.Max(32, (int)parsed.GetBlockInfo(part, 0).Region.Height)) switch {
            (true, _, _) => [reader => reader.ReadPart(part)],
            (false, { IsTiled: true }, _) => [.. Enumerable.Range(0, parsed.GetNumBlocks(part)).Select(index => parsed.GetBlockInfo(part, index))
                .Where(static block => block is { LevelX: 0, LevelY: 0 })
                .Select(Func<ExrReader, ReaderResult<Part>> (block) => reader => reader.ReadTile(part, block.TileX, block.TileY))],
            (false, { DataWindow: var data }, var rows) => [.. Enumerable.Sequence((long)data.MinY, data.MaxY, rows)
                .Select(Func<ExrReader, ReaderResult<Part>> (top) => reader => reader.ReadScanlines(part, (int)top, (int)long.Min(rows, data.MaxY - top + 1)))],
        };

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

    private static Option<string> InteropOf(Header header) => Text(toSeq(header.Attributes), InteropId);
}
