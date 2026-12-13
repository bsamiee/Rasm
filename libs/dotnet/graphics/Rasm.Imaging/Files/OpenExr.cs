using System.Drawing;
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

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrChannels {
    public static readonly ExrChannels Rgb = new(["R", "G", "B"], color: true);
    public static readonly ExrChannels Rgba = new(["R", "G", "B", "A"], color: true);
    public static readonly ExrChannels Coordinates = new(["R", "G", "B", "A"], color: false);
    public static readonly ExrChannels Z = new(["Z"], color: false);
    public static readonly ExrChannels Xyz = new(["X", "Y", "Z"], color: false);
    public static readonly ExrChannels V = new(["V"], color: false);

    internal Seq<string> Names { get; }
    internal bool Color { get; }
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
            new PixelPass.Data(new ImageSource.Frame(new PixelFrame(default, size, size, block => {
                Span<Vector4> table = MemoryMarshal.Cast<float, Vector4>(block);
                table.Clear();
                foreach ((ushort id, Vector3 color) in colors)
                    table[id] = new Vector4(color, 1f);
            }))))));

    // --- [CASES]

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, Option<Gamut> Gamut, bool Multipart) : ImageFile {
        private static readonly WriterLimits s_limits = new(
            maximumParts: int.MaxValue, maximumChannelsPerPart: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumHeaderByteCount: long.MaxValue,
            maximumBlocksPerPart: int.MaxValue, maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue,
            maximumUncompressedBlockByteCount: int.MaxValue, maximumEncodedBlockByteCount: int.MaxValue);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => from floating in IO.lift(Fault.Unless(Depth.Levels.IsNone, ImagingReason.Unsupported, Depth))
               from canvas in IO.lift(Canvas(Layers.Map(static layer => layer.Pixels), windowed: !Multipart))
               from image in IO.lift(() => new Image((Multipart ? Layers.Map(static layer => Seq(layer)) : [Layers]).Map(layers => Assembled(layers, canvas.Extent, metadata))))
                   .Catch(static error => error.HasException<ArgumentException>(), error => IO.fail<Image>(Fault.Of(ImagingReason.Refused, Layers.Map(static layer => layer.Name), inner: error)))
               from result in IO.liftVAsync(environment => ExrFile.SaveToStreamAsync(image, stream, new WriterOptions(s_limits, forceMultipart: Multipart), environment.Token))
               from written in IO.lift(result.IsSuccess ? Fin.Succ(unit) : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New)))
               select written;

        private Part Assembled(Seq<ExrLayer<PixelFrame>> layers, PixelExtent canvas, FileMetadata metadata) {
            Rectangle window = layers[0].Pixels.Window;
            Seq<ChannelBuffer> buffers = layers.Bind(Buffers).Strict();
            Seq<(string Name, string Text)> text = [
                ("capDate", metadata.Stamp),
                ("Software", metadata.Software),
                .. (layers.Exists(static layer => layer.Channels.Color) ? Gamut.Bind(static gamut => gamut.InteropId) : InteropData).Map(static id => (InteropId, id)).ToSeq(),
                .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
            ];
            Header header = new Header(
                PartType.Scanline,
                new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                buffers.Map(static buffer => new Channel(buffer.Name, buffer.PixelType)),
                compression: Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Channels.Color) ? Compression.ZIP : Codec.Method,
                displayWindow: new Box2i(0, 0, canvas.Width - 1, canvas.Height - 1),
                name: (Multipart ? layers[0].Name : None).Fold<string?>(state: null, static (_, name) => name),
                chromaticities: Gamut.Filter(static gamut => gamut.InteropId.IsNone).Map(static gamut => gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
                    (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                    (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                attributes: text.Map(static attribute => new HeaderAttribute(attribute.Name, "string", Encoding.UTF8.GetBytes(attribute.Text))))
                .WithFloatAttribute("utcOffset", (float)-metadata.Created.Offset.TotalSeconds)
                .WithFloatAttribute("xDensity", (float)metadata.Density);
            return new Part(header, [new FlatLevel(0, 0, header.DataWindow, buffers)], isComplete: true);
        }

        private Seq<ChannelBuffer> Buffers(ExrLayer<PixelFrame> layer) {
            OutputDepth depth = layer.Channels.Color ? Depth : OutputDepth.Float32;
            string prefix = layer.Name.Match(Some: static name => name + ".", None: static () => "");
            PixelType storage = depth.Bits is 16 ? PixelType.Half : PixelType.Float;
            int count = layer.Pixels.Size.Width * layer.Pixels.Size.Height;
            using SpanOwner<Vector4> associated = SpanOwner<Vector4>.Allocate(layer.Channels.Color ? count : 0);
            using SpanOwner<float> plane = SpanOwner<float>.Allocate(count);
            using SpanOwner<byte> encoded = SpanOwner<byte>.Allocate(count * depth.SampleBytes);
            ReadOnlySpan<Vector4> straight = MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block);
            Associated(straight[..associated.Length], associated.Span);
            ReadOnlySpan2D<float> samples = MemoryMarshal.Cast<Vector4, float>(layer.Channels.Color ? associated.Span : straight).AsSpan2D(count, 4);
            ChannelBuffer[] buffers = new ChannelBuffer[layer.Channels.Names.Count];
            for (int component = 0; component < buffers.Length; component++)
            {
                samples.GetColumn(component).CopyTo(plane.Span);
                depth.Encode(plane.Span, encoded.Span);
                buffers[component] = new ChannelBuffer(prefix + layer.Channels.Names[component], storage, encoded.Span);
            }

            return toSeq(buffers);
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
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    private static bool Claimed(Stream stream) {
        Span<byte> magic = stackalloc byte[sizeof(uint)];
        int count = stream.ReadAtLeast(magic, magic.Length, throwOnEndOfStream: false);
        stream.Position = 0;
        return ExrFile.IsExr(magic[..count]);
    }

    private static IO<PixelFrame> Loaded(Stream stream, Option<string> layer)
        => (from source in use(() => new StreamDataSource(stream, leaveOpen: true))
            from reader in use(() => ExrReader.OpenAsyncSource(source, s_whole))
            from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
            from chosen in IO.lift(Opened(parsed).Bind(_ => Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer)))
            from part in IO.liftVAsync(environment => reader.ReadPartAsync(chosen.Index, environment.Token))
            from read in IO.lift(Opened(part.Operation).Bind(_ => Optional(part.Value).ToFin(Fault.Of(ImagingReason.Refused, part.Status))).Bind(held => Layer(held, chosen.Channels)))
            select read).Bracket();

    private static Fin<Unit> Opened(ReaderResult result)
        => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Seq<(Channel Channel, string Name)> Channels)> Chosen(Seq<Header> headers, Option<string> layer)
        => headers.Map(static (header, index) => (Index: index, Header: header))
            .Bind(part => LayersOf(part.Header).Filter(held => layer.IsNone || held.Layer == layer).Map(held => (part.Index, part.Header, held.Channels)))
            .Filter(static held => Rows(held.Channels.Map(static channel => channel.Name)).IsSome) switch {
                var answering => answering.Find(static held => !held.Header.IsDeep).Map(static held => (held.Index, held.Channels))
                    .ToFin(answering.Head.Match(Some: static held => Fault.Of(ImagingReason.Unsupported, held.Header.Name), None: () => Fault.Of(ImagingReason.NoSamples, layer))),
            };

    private static Seq<(Option<string> Layer, Seq<(Channel Channel, string Name)> Channels)> LayersOf(Header header)
        => toSeq(toSeq(header.Channels)
            .Map(static channel => (Channel: channel, Dot: channel.Name.LastIndexOf('.')))
            .GroupBy(static held => held.Dot > 0 ? Some(held.Channel.Name[..held.Dot]) : Option<string>.None)
            .OrderBy(static layer => layer.Key.IsSome)
            .Select(static layer => (Layer: layer.Key, Channels: toSeq(layer.Select(static held => (held.Channel, Name: held.Channel.Name[(held.Dot + 1)..]))))));

    private static Option<(Seq<(int Component, int Channel)> Rows, bool Associated)> Rows(Seq<string> names)
        => toSeq(names.Choose(static (channel, name) => s_roles.TryGetValue(name, out (int Family, int Component) role) ? Some((role.Family, role.Component, Channel: channel)) : None)
            .OrderBy(static row => row.Family)
            .DistinctBy(static row => row.Component)) switch {
                [] => None,
                var filled => Some((
                    (filled.Filter(static row => row.Component < 3) is [var lone]
                        ? filled + Seq(0, 1, 2).Filter(component => component != lone.Component).Map(component => lone with { Component = component })
                        : filled).Map(static row => (row.Component, row.Channel)),
                    filled.Exists(static row => row is { Family: 0, Component: 3 }))),
            };

    private static Fin<PixelFrame> Layer(Part part, Seq<(Channel Channel, string Name)> channels)
        => from level in (part.GetLevel(0, 0) is FlatLevel flat ? Some(flat) : None).ToFin(Fault.Of(ImagingReason.Unsupported, part.Header.Name))
           let kept = new Part(
               new Header(
                   PartType.Scanline, part.Header.DataWindow,
                   channels.Map(static held => new Channel(held.Name, held.Channel.PixelType, held.Channel.XSampling, held.Channel.YSampling, held.Channel.PerceptuallyLinear)),
                   displayWindow: part.Header.DisplayWindow, chromaticities: part.Header.Chromaticities),
               [new FlatLevel(0, 0, level.Region, channels.Map(held => level.GetChannel(held.Channel.Name) switch {
                var buffer when string.Equals(buffer.Name, held.Name, StringComparison.Ordinal) => buffer,
                var buffer => new ChannelBuffer(held.Name, buffer.PixelType, buffer.Data),
            }))],
               isComplete: true)
           let samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept)
           let interop = toSeq(part.Header.Attributes).Find(static attribute => attribute is { Name: InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data))
           from header in (
                   Rows(toSeq(samples.ChannelNames)).ToFin(Fault.Of(ImagingReason.NoSamples, part.Header.Name)),
                   PixelExtent.Validated(int.CreateSaturating(part.Header.DisplayWindow.Width), int.CreateSaturating(part.Header.DisplayWindow.Height)))
               .Apply(static (layout, extent) => (Layout: layout, Extent: extent))
               .As()
           let origin = new Point(part.Header.DataWindow.MinX - part.Header.DisplayWindow.MinX, part.Header.DataWindow.MinY - part.Header.DisplayWindow.MinY)
           let placed = Rectangle.Intersect(new Rectangle(origin, new Size(samples.Width, samples.Height)), new Rectangle(0, 0, header.Extent.Width, header.Extent.Height))
           let missingAlpha = !header.Layout.Rows.Exists(static row => row.Component is 3)
           let unassociate = header.Layout.Associated && interop != InteropData
           select new PixelFrame(Point.Empty, header.Extent, header.Extent, block => {
               Span2D<Vector4> canvas = MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(header.Extent.Height, header.Extent.Width);
               canvas.Clear();
               for (int y = placed.Top; y < placed.Bottom; y++)
               {
                   Span<Vector4> line = canvas.GetRowSpan(y)[placed.Left..placed.Right];
                   ReadOnlySpan2D<float> source = samples.Data
                       .Slice((((y - origin.Y) * samples.Width) + (placed.Left - origin.X)) * samples.Channels, placed.Width * samples.Channels)
                       .AsSpan2D(placed.Width, samples.Channels);
                   Span2D<float> target = MemoryMarshal.Cast<Vector4, float>(line).AsSpan2D(placed.Width, 4);
                   if (missingAlpha)
                       target.GetColumn(3).Fill(1f);
                   foreach ((int component, int channel) in header.Layout.Rows)
                       source.GetColumn(channel).CopyTo(target.GetColumn(component));
                   if (unassociate)
                       Unassociated(line);
               }
           });
}
