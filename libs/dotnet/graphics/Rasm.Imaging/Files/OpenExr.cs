using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Traversals;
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
    internal Option<(FileGeneration File, Box2i Data, Box2i Display, Compression Compression, Seq<(PixelType Type, int X, int Y)> Samples)> Generation { get; init; }
    public Option<string> Name => Layer || PartName;
    public Seq<string> Components => Channels.Map(Component);
    public Option<string> DefaultSample => Channels is [var single] && Component(single) is not "Y" ? Some(single) : None;

    internal static string Component(string name) => name[(name.LastIndexOf('.') + 1)..].ToUpperInvariant();
}

public sealed class ChannelNaming(string beautyLayer, Func<GuideRole, string> guideName, string positionLayer, string inverseDepthLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public ExrLayer<PixelFrame> Beauty(PixelFrame beauty, bool alpha) => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public static ExrChannels Layout(GuideRole role)
        => role.Map(depth: ExrChannels.Z, normal: ExrChannels.Xyz, albedo: ExrChannels.Rgb, objectId: ExrChannels.V, materialId: ExrChannels.V);

    public ExrLayer<PixelPass> Guide(GuideRole role, PixelPass plane, Option<Camera> view = default)
        => new(guideName(role), role == GuideRole.Normal
            ? new PixelPass.Point(plane, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp)))
            : plane, Layout(role));

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera)
        => new(positionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<PixelPass> InverseDepth(PixelPass distance)
        => new(inverseDepthLayer, new PixelPass.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Z);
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

internal sealed record ExrLayout(Seq<(Channel Kept, Channel? Source, Half Constant)> Channels, Option<AlphaConvention> Alpha, bool LuminanceChroma = false) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1), (ExrChannels.Opacity, 3, 3),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static Option<ExrLayout> Of(Seq<(string Name, Channel Channel)> channels)
        => channels.Map(static held => held.Name).ToFrozenSet(StringComparer.Ordinal) switch {
            var names when names.IsSupersetOf(["Y", "RY", "BY"]) && !names.Overlaps(["R", "G", "B"])
                => new ExrLayout(channels.Map(static held => Renamed(held.Name, held.Channel)), Some(names.Contains("A") ? AlphaConvention.Associated : AlphaConvention.Opaque), LuminanceChroma: true),
            _ => toSeq(channels.Choose(static held => s_roles.TryGetValue(held.Name, out (int Family, int Component) role)
                    ? Some((role.Family, role.Component, held.Channel))
                    : None)
                .OrderBy(static row => row.Family)) switch {
                    [] => None,
                    var filled => Placed(filled.Strict(), filled.Find(static row => row.Component < 3).Map(static row => row.Family).IfNone(filled[0].Family)),
                },
        };

    private static ExrLayout Placed(Seq<(int Family, int Component, Channel Channel)> filled, int family) {
        Seq<(int Family, int Component, Channel Channel)> primary = filled.Filter(row => row.Family == family && row.Component < 3);
        Option<Channel> lone = primary is [var one] ? Some(one.Channel) : None;
        bool color = family is 0 || lone.Exists(static channel => ExrPlane.Component(channel.Name) is "Y");
        Option<(int Family, int Component, Channel Channel)> alpha = filled.Find(row => row.Component is 3 && row.Family == family)
            | filled.Find(row => color && row.Component is 3 && row.Family is 0 or 3);
        return new ExrLayout(
            Seq(0, 1, 2, 3).Map(component => (component is 3 ? alpha.Map(static row => row.Channel) :
                    primary.Find(row => row.Component == component).Map(static row => row.Channel) | lone).Match(
                Some: channel => Renamed(component.ToString(CultureInfo.InvariantCulture), channel),
                None: () => Constant(component.ToString(CultureInfo.InvariantCulture), component is 3 ? Half.One : Half.Zero))).Strict(),
            color && !primary.IsEmpty ? Some(alpha.Match(static row => row.Family is 3 ? AlphaConvention.Straight : AlphaConvention.Associated,
                static () => AlphaConvention.Opaque)) : None);
    }

    private static (Channel Kept, Channel? Source, Half Constant) Renamed(string name, Channel channel)
        => (new Channel(name, channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear), channel, Half.Zero);

    internal static ExrLayout Scalar(Channel channel)
        => new(Seq(Renamed("0", channel), Renamed("1", channel), Renamed("2", channel), Constant("3", Half.One)), None);

    internal static Option<ExrLayout> Default(Seq<(string Name, Channel Channel)> channels)
        => Of(channels) || channels.Head.Map(static held => Scalar(held.Channel));

    private static (Channel Kept, Channel? Source, Half Constant) Constant(string name, Half value)
        => (new Channel(name, PixelType.Half), null, value);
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
        try {
            Writer.Dispose();
        } finally {
            _bytes.Dispose();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class OpenExr {

    // --- [WRITING]

    public static IO<Unit> Written(ImageFile.Exr file, FileMetadata metadata, Stream stream)
        => from canvas in IO.lift(
               from floating in Fault.Unless(ImageFile.Exr.Depths.Exists(depth => depth == file.Depth), ImagingReason.Unsupported, file.Depth)
               from held in ImageFile.Canvas(file.Layers.Map(static layer => layer.Pixels))
               from aligned in Fault.Unless(file.Multipart || file.Layers.ForAll(layer => layer.Pixels.Window == held.Frame.Window),
                   ImagingReason.Mismatch, file.Layers.Map(static layer => layer.Pixels.Window))
               from linear in Fault.Unless(held.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, held.Encoding)
               select held)
           from layers in IO.lift(file.Layers.Traverse(layer => Try.lift(() => LayerPlan.Of(layer, file.Depth)).Run()
               .MapFail(error => Fault.Contextualize(error, ImagingReason.Refused, layer.Name))).As())
           let parts = file.Multipart ? layers.Map(static layer => Seq(layer)) : Seq(layers)
           from headers in IO.lift(parts.Traverse(part => Described(file, part, canvas, metadata)).As())
           let lane = Lane(file, headers)
           from written in lane.Bind(first => Stored(parts, lane, first, stream)).Bracket()
           select written;

    private static IO<Unit> Stored(Seq<Seq<LayerPlan>> parts, IO<ExrLane> lane, ExrLane first, Stream stream) {
        (int Part, Box2i Region)[] blocks = [.. Enumerable.Range(0, parts.Count)
            .SelectMany(part => Enumerable.Range(0, first.Writer.GetNumBlocks(part)).Select(block => (part, first.Writer.GetBlockInfo(part, block).Region)))];
        long start = stream.Position;
        ReadOnlyMemory<byte> prefix = first.Written;
        byte[] offsets = new byte[sizeof(ulong) * blocks.Length];
        return from opened in IO.liftVAsync(environment => stream.WriteAsync(prefix, environment.Token).ToUnit())
               from stored in Kernels.Ordered(
                   blocks.Length,
                   lane,
                   (index, held) => {
                       (int part, Box2i region) = blocks[index];
                       _ = held.Encode(writer => writer.WriteScanlineBlock(part, region.MinY, [.. parts[part].AsEnumerable().SelectMany(layer => layer.Buffers(region))]));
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
        => from lane in use(() => new ExrLane(new WriterOptions(forceMultipart: file.Multipart)))
           from begun in IO.lift(() => headers.Iter(header => ignore(lane.Writer.AddPart(header))))
               .Catch(static error => error.HasException<ArgumentException>(),
                   error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, headers.Map(static header => header.Name), inner: error)))
           from prefixed in IO.lift(() => lane.Encode(static writer => writer.Begin()))
           select lane;

    private static Fin<Header> Described(ImageFile.Exr file, Seq<LayerPlan> layers, (PixelFrame Frame, Option<ColorEncoding> Encoding) canvas, FileMetadata metadata) {
        Rectangle window = layers[0].Source.Pixels.Window;
        bool colored = layers.Exists(static layer => layer.Colored);
        Seq<(string Name, string Text)> text = [
            .. metadata.Stamp.Map(static stamp => (CapDate, stamp)).ToSeq(),
            .. metadata.Software.Map(static software => (Software, software)).ToSeq(),
            .. (colored ? canvas.Encoding.Bind(static encoding => encoding.Gamut.InteropId) : InteropData).Map(static id => (InteropId, id)).ToSeq(),
            .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
        ];
        return from matched in Fault.Unless(!colored || layers.ForAll(static layer => layer.Source.Channels.Alpha.IsNone || layer.Colored), ImagingReason.Mismatch,
                   layers.Map(static layer => (layer.Source.Name, layer.Source.Pixels.Content)))
               from header in Try.lift(() => new Header(
                    PartType.Scanline,
                    new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                    layers.Bind(static layer => layer.Channels),
                    compression: file.Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Colored) ? Compression.ZIP : file.Codec.Method,
                    displayWindow: new Box2i(0, 0, canvas.Frame.Extent.Width - 1, canvas.Frame.Extent.Height - 1),
                    name: (file.Multipart ? layers[0].Source.Name : None).Fold<string?>(state: null, static (_, name) => name),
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

    private sealed record LayerPlan(ExrLayer<PixelFrame> Source, OutputDepth Depth, Seq<Channel> Channels, bool Colored, Option<AlphaConvention> Conversion) {
        internal static LayerPlan Of(ExrLayer<PixelFrame> source, OutputDepth colorDepth) {
            bool colored = source is { Channels.Alpha.IsSome: true, Pixels.Content: PixelContent.Colors };
            OutputDepth depth = colored ? colorDepth : OutputDepth.Float32;
            PixelType type = depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float;
            return new LayerPlan(source, depth, source.Name.Fold(source.Channels.Names, static (channels, name) => channels.Map(channel => $"{name}.{channel}"))
                .Map(name => new Channel(name, type)).Strict(), colored,
                source.Channels.Alpha.Filter(alpha => source.Pixels.Content is PixelContent.Colors colors && colors.Alpha != alpha));
        }

        internal ChannelBuffer[] Buffers(Box2i region) {
            int count = Source.Pixels.Size.Width * (int)region.Height;
            int offset = Source.Pixels.Size.Width * (region.MinY - Source.Pixels.Origin.Y);
            using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(Conversion.IsSome ? count : 0);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(count * Depth.SampleBytes);
            Conversion.Iter(alpha => alpha.Convert(MemoryMarshal.Cast<float, Vector4>(Source.Pixels.Block).Slice(offset, count), pixels.Span));
            return [.. Channels.Map((channel, component) => {
                ReadOnlySpan<float> block = Conversion.IsSome ? MemoryMarshal.Cast<Vector4, float>(pixels.Span) : Source.Pixels.Block.Slice(4 * offset, 4 * count);
                block.AsSpan2D(count, 4).GetColumn(component).CopyTo(samples.Span);
                Depth.Encode(samples.Span, encoded.Span);
                Depth.ToLittleEndian(encoded.Span);
                return new ChannelBuffer(channel.Name, channel.PixelType, encoded.Span);
            })];
        }
    }

    // --- [READING]

    private const string InteropId = "colorInteropID";
    private const string InteropData = "data";
    private const string CapDate = "capDate";
    private const string Software = "Software";
    private const string UtcOffset = "utcOffset";
    private const string XDensity = "xDensity";
    internal static IO<Seq<string>> Layers(Stream stream)
        => Parsed(stream, static reader => IO.pure(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader)
            .Bind(static header => PartName(header).ToSeq() + Groups(header).Choose(static group => group.Layer)).Distinct().Strict()));

    private static (Option<string> Prefix, string Name, Channel Channel) Named(Channel channel)
        => channel.Name.LastIndexOf('.') is > 0 and var dot
            ? (Some(channel.Name[..dot]), channel.Name[(dot + 1)..], channel)
            : (None, channel.Name, channel);

    internal static IO<Seq<ExrPlane>> Planes(FileStream stream)
        => Parsed(stream, reader => IO.lift(() => {
            FileGeneration generation = FileGeneration.Of(stream.SafeFileHandle);
            return toSeq(Range(0, reader.NumParts)).Bind(index => {
                Header header = reader.GetHeader(index);
                return Groups(header).Map(group => new ExrPlane(index, PartName(header), group.Layer, group.Channels.Map(static channel => channel.Channel.Name).Strict(),
                    header.IsDeep, ExrLayout.Of(group.Channels).Map(layout => ContentOf(header, layout)).IfNone(static () => new PixelContent.Values())) {
                    DisplayExtent = Extent(header.DisplayWindow).ToOption(), Generation = Some(Generation(generation, header, group.Channels)),
                });
            }).Strict();
        }));

    private static Option<string> PartName(Header header) => Optional(header.Name).Filter(static name => name.Length > 0);

    private static (FileGeneration File, Box2i Data, Box2i Display, Compression Compression, Seq<(PixelType Type, int X, int Y)> Samples) Generation(
        FileGeneration file, Header header, Seq<(string Name, Channel Channel)> channels)
        => (file, header.DataWindow, header.DisplayWindow, header.Compression,
            channels.Map(static row => (row.Channel.PixelType, row.Channel.XSampling, row.Channel.YSampling)).Strict());

    private static Seq<(Option<string> Layer, Seq<(string Name, Channel Channel)> Channels)> Groups(Header header)
        => toSeq(header.Channels.Select(Named).GroupBy(static channel => channel.Prefix).OrderBy(static group => group.Key.IsSome)
            .Select(static group => (group.Key, toSeq(group.Select(static channel => (channel.Name, channel.Channel))).Strict())));

    internal static IO<PixelFrame> Loaded(FileStream stream, Option<string> layer)
        => Parsed(stream, reader => IO.lift(Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer))
            .Bind(chosen => Decoded(reader, stream.SafeFileHandle, chosen.Index, chosen.Header, chosen.Layout)));

    internal static IO<PixelFrame> Loaded(FileStream stream, ExrPlane plane, Option<string> channel)
        => Parsed(stream, reader =>
            from present in IO.lift(Fault.Unless(plane.Part >= 0 && plane.Part < reader.NumParts, ImagingReason.NoSamples, plane))
            let header = reader.GetHeader(plane.Part)
            from flat in IO.lift(Fault.Unless(!header.IsDeep, ImagingReason.Unsupported, header.Name))
            from channels in IO.lift(Groups(header).Find(candidate => candidate.Layer == plane.Layer)
                .Map(static candidate => candidate.Channels)
                .ToFin(Fault.Of(ImagingReason.NoSamples, plane)))
            from current in IO.lift(Fault.Unless(PartName(header) == plane.PartName
                && channels.Map(static held => held.Channel.Name).Strict() == plane.Channels
                && plane.DisplayExtent.ForAll(extent => Extent(header.DisplayWindow).ToOption() == Some(extent))
                && plane.Generation.ForAll(known => Generation(FileGeneration.Of(stream.SafeFileHandle), header, channels).Equals(known)
                    && (ExrLayout.Of(channels).Map(current => ContentOf(header, current)).IfNone(static () => new PixelContent.Values()) == plane.Content)),
                ImagingReason.Mismatch, plane))
            from layout in IO.lift(channel.Match(
                Some: name => channels.Find(held => string.Equals(held.Channel.Name, name, StringComparison.Ordinal)).Map(static held => ExrLayout.Scalar(held.Channel)),
                None: () => ExrLayout.Default(channels))
                .ToFin(Fault.Of(ImagingReason.NoSamples, (plane, channel))))
            from frame in Decoded(reader, stream.SafeFileHandle, plane.Part, header, layout)
            select frame);

    private static IO<PixelFrame> Decoded(ExrReader reader, SafeFileHandle file, int index, Header header, ExrLayout layout)
        => from extent in IO.lift(Extent(header.DisplayWindow))
           from size in IO.lift(Extent(header.DataWindow))
           let source = layout.LuminanceChroma ? null : layout.Channels[0].Source
           let exact = source is { PixelType: PixelType.UInt } ? new Memory2D<uint>(new uint[size.Width * size.Height], size.Height, size.Width) : default
           from frame in PixelFrame.Filled(
               new Point(int.CreateSaturating((long)header.DataWindow.MinX - header.DisplayWindow.MinX),
                   int.CreateSaturating((long)header.DataWindow.MinY - header.DisplayWindow.MinY)),
               size, extent, ContentOf(header, layout), canvas => Painted(reader, file, index, header, layout, canvas, exact))
           select exact.IsEmpty ? frame : frame.WithUInt32Samples(exact);

    internal static IO<FileMetadata> Described(Stream stream) => Parsed(stream, static reader => IO.pure(Stated(reader.GetHeader(0))));

    private static IO<T> Parsed<T>(Stream stream, Func<ExrReader, IO<T>> read)
        => IO.lift(() => new StreamDataSource(stream, leaveOpen: true)).Using(source =>
            IO.lift(() => ExrReader.OpenAsyncSource(source)).Using(reader =>
                from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
                from opened in IO.lift(Opened(parsed))
                from held in read(reader)
                select held));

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

    private static IO<Unit> Painted(ExrReader reader, SafeFileHandle file, int part, Header header, ExrLayout layout, Memory2D<Vector4> canvas, Memory2D<uint> exact) {
        bool sampled = layout.Channels.Exists(static held => held.Kept is not { XSampling: 1, YSampling: 1 });
        return sampled ? IO.liftVAsync(environment => reader.ReadPartAsync(part, environment.Token)).Bind(result => IO.lift(Paint(result))) : Kernels.Banded(
            Reads(reader, part, header), use(() => ExrReader.OpenSource(new PositionedSource(file)))
                .Bind(static opened => IO.lift(Opened(opened.ParseHeader()).Map(_ => opened))), (opened, read) => Paint(read(opened)));

        Fin<Unit> Paint(ReaderResult<Part> result)
            => Opened(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status)))
                .Map(pixels => Painted(pixels.GetLevel(0, 0), header, layout, canvas, exact));
    }

    private static Fin<Unit> Opened(ReaderResult result) => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Header Header, ExrLayout Layout)> Chosen(Seq<Header> headers, Option<string> layer)
        => toSeq(headers.Map(static (header, index) => (Header: header, Index: index)).Bind(static part => Groups(part.Header).Choose(group => {
            Option<ExrLayout> layout = ExrLayout.Of(group.Channels);
            return (layout || group.Channels.Head.Map(static channel => ExrLayout.Scalar(channel.Channel)))
                .Map(held => (Prefix: group.Layer, part.Index, part.Header, Layout: held, Known: layout.IsSome));
        }))
                .Filter(row => layer.ForAll(name => row.Prefix == Some(name) || string.Equals(row.Header.Name, name, StringComparison.Ordinal)))
                .OrderBy(static row => row.Header.IsDeep)
                .ThenBy(row => layer.Exists(name => row.Prefix != Some(name)))
                .ThenByDescending(static row => row.Known))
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
        if (!exact.IsEmpty && layout.Channels[0].Source is { } source)
            CopyUInt32(level, source, exact.Span.Slice(top, left, height, width));

        Span2D<Vector4> destination = canvas.Span.Slice(top, left, height, width);
        return BitConverter.IsLittleEndian && !layout.LuminanceChroma && layout.Channels.ForAll(static held => held.Kept is { XSampling: 1, YSampling: 1 })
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
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(destination.Width * destination.Height));
        for (int component = 0; component < layout.Channels.Count; component++) {
            (_, Channel? source, Half fill) = layout.Channels[component];
            ReadOnlySpan<byte> bytes = source is null ? [] : level.GetChannel(source.Name).Data;
            switch (source?.PixelType) {
                case PixelType.Float: MemoryMarshal.Cast<byte, float>(bytes).CopyTo(samples.Span); break;
                case PixelType.UInt: TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, uint>(bytes), samples.Span); break;
                case PixelType.Half: TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, Half>(bytes), samples.Span); break;
                default: samples.Span.Fill((float)fill); break;
            }

            for (int y = 0; y < destination.Height; y++)
                samples.Span.Slice(y * destination.Width, destination.Width).CopyTo(
                    MemoryMarshal.Cast<Vector4, float>(destination.GetRowSpan(y)).AsSpan2D(destination.Width, 4).GetColumn(component));
        }

        return unit;
    }

    private static Unit Converted(Header header, PartLevel level, ExrLayout layout, Span2D<Vector4> destination) {
        Part kept = new(
            new Header(PartType.Scanline, level.Region, layout.Channels.Map(static held => held.Kept), chromaticities: header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, layout.Channels.Map(held => new ChannelBuffer(held.Kept.Name, held.Kept.PixelType,
                held.Source is { } source ? level.GetChannel(source.Name).Data
                    : MemoryMarshal.AsBytes(Enumerable.Repeat(held.Constant, checked((int)(level.Width * level.Height))).ToArray().AsSpan()))))],
            isComplete: true);
        InterleavedFloatImage samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept);
        MemoryMarshal.Cast<float, Vector4>(samples.Data).AsSpan2D(samples.Height, samples.Width).CopyTo(destination);
        return unit;
    }

    private static Option<string> InteropOf(Header header) => Text(toSeq(header.Attributes), InteropId);
}

file sealed class PositionedSource(SafeFileHandle file) : IExactDataSource {
    public bool HasKnownLength => true;
    public long Length { get; } = RandomAccess.GetLength(file);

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
