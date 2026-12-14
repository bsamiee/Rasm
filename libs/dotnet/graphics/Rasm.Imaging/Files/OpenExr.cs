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
                Vector4[] table = new Vector4[size.Width * size.Height];
                _ = colors.Pairs.Iter(entry => table[entry.Key] = new Vector4(entry.Value, 1f));
                table.CopyTo(MemoryMarshal.Cast<float, Vector4>(block));
            }))))));

    // --- [CASES]

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, Option<Gamut> Gamut, bool Multipart) : ImageFile {
        private static readonly WriterLimits s_limits = new(
            maximumParts: int.MaxValue, maximumChannelsPerPart: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumHeaderByteCount: long.MaxValue,
            maximumBlocksPerPart: int.MaxValue, maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue,
            maximumUncompressedBlockByteCount: int.MaxValue, maximumEncodedBlockByteCount: int.MaxValue);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => (from floating in IO.lift(Fault.Unless(Depth.Levels.IsNone, ImagingReason.Unsupported, Depth))
                from canvas in IO.lift(Canvas(Layers.Map(static layer => layer.Pixels), windowed: !Multipart))
                from sink in use(() => new StreamDataSink(stream, stream.Position, leaveOpen: true))
                from writer in use(() => ExrWriter.OpenAsyncSink(sink, new WriterOptions(s_limits, forceMultipart: Multipart)))
                from parts in IO.lift<Seq<(int Index, Seq<ExrLayer<PixelFrame>> Layers)>>(() => (Multipart ? Layers.Map(static layer => Seq(layer)) : Seq(Layers))
                    .Map(layers => (writer.AddPart(Described(layers, canvas.Extent, metadata)), layers)).Strict())
                    .Catch(static error => error.HasException<ArgumentException>(), error => IO.fail<Seq<(int Index, Seq<ExrLayer<PixelFrame>> Layers)>>(
                        Fault.Of(ImagingReason.Refused, Layers.Map(static layer => layer.Name), inner: error)))
                let steps = Enumerable.Empty<Func<CancellationToken, ValueTask<WriterResult>>>()
                    .Append(writer.BeginAsync)
                    .Concat(parts.AsEnumerable().SelectMany(part => Enumerable.Range(0, writer.GetNumBlocks(part.Index)).Select(Func<CancellationToken, ValueTask<WriterResult>> (block) => token => {
                        Box2i region = writer.GetBlockInfo(part.Index, block).Region;
                        return writer.WriteScanlineBlockAsync(part.Index, region.MinY, [.. part.Layers.AsEnumerable().SelectMany(layer => Buffers(layer, region))], token);
                    })))
                    .Append(writer.EndAsync)
                from outcome in IO.liftVAsync(environment => steps.ToAsyncEnumerable()
                    .Select(static (step, token) => step(token))
                    .Select(static result => result.IsSuccess ? Fin.Succ(unit) : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New)))
                    .FirstOrDefaultAsync(static outcome => outcome.IsFail, unit, environment.Token))
                from written in IO.lift(outcome)
                select written).Bracket();

        private Header Described(Seq<ExrLayer<PixelFrame>> layers, PixelExtent canvas, FileMetadata metadata) {
            Rectangle window = layers[0].Pixels.Window;
            Seq<(string Name, string Text)> text = [
                ("capDate", metadata.Stamp),
                ("Software", metadata.Software),
                .. (layers.Exists(static layer => layer.Channels.Color) ? Gamut.Bind(static gamut => gamut.InteropId) : InteropData).Map(static id => (InteropId, id)).ToSeq(),
                .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
            ];
            return new Header(
                PartType.Scanline,
                new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                layers.Bind(layer => Stored(layer).Names.Map(name => new Channel(name, Stored(layer).Type))),
                compression: Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Channels.Color) ? Compression.ZIP : Codec.Method,
                displayWindow: new Box2i(0, 0, canvas.Width - 1, canvas.Height - 1),
                name: (Multipart ? layers[0].Name : None).Fold<string?>(state: null, static (_, name) => name),
                chromaticities: Gamut.Filter(static gamut => gamut.InteropId.IsNone).Map(static gamut => gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
                    (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                    (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                attributes: text.Map(static attribute => new HeaderAttribute(attribute.Name, "string", Encoding.UTF8.GetBytes(attribute.Text))))
                .WithFloatAttribute("utcOffset", (float)-metadata.Created.Offset.TotalSeconds)
                .WithFloatAttribute("xDensity", (float)metadata.Density);
        }

        private (Seq<string> Names, OutputDepth Depth, PixelType Type) Stored(ExrLayer<PixelFrame> layer)
            => (layer.Channels.Names.Map(channel => layer.Name.Match(Some: name => $"{name}.{channel}", None: () => channel)),
                layer.Channels.Color ? Depth : OutputDepth.Float32,
                layer.Channels.Color && Depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float);

        private ChannelBuffer[] Buffers(ExrLayer<PixelFrame> layer, Box2i region) {
            (Seq<string> names, OutputDepth depth, PixelType type) = Stored(layer);
            Action<ReadOnlySpan<Vector4>, Span<Vector4>> store = layer.Channels.Color ? static (from, into) => from.Into(into, default(Associated)) : static (from, into) => from.CopyTo(into);
            int count = layer.Pixels.Size.Width * (int)region.Height;
            using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(count);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(count * depth.SampleBytes);
            store(MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block).Slice(layer.Pixels.Size.Width * (region.MinY - layer.Pixels.Origin.Y), count), pixels.Span);
            return [.. names.Map((name, component) => {
                MemoryMarshal.Cast<Vector4, float>(pixels.Span).AsSpan2D(count, 4).GetColumn(component).CopyTo(samples.Span);
                depth.Encode(samples.Span, encoded.Span);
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
            from extent in IO.lift(PixelExtent.Validated(int.CreateSaturating(chosen.Header.DisplayWindow.Width), int.CreateSaturating(chosen.Header.DisplayWindow.Height)))
            from frame in PixelFrame.Filled(extent, canvas => Painted(reader, path, chosen, canvas))
            select frame).Bracket();

    private static IO<Unit> Painted(ExrReader reader, string path, (int Index, Header Header, ExrLayout Layout) chosen, Memory2D<Vector4> canvas) {
        bool straight = chosen.Layout.Associated && InteropOf(chosen.Header) != InteropData;
        canvas.Span.Clear();
        return Kernels.Banded(
            Reads(reader, chosen.Index, chosen.Layout.Channels.Exists(static held => held.Kept is not { XSampling: 1, YSampling: 1 })),
            use(() => ExrReader.OpenSource(new StreamDataSource(File.OpenRead(path)), new ReaderOptions(s_whole.Limits, leaveOpen: false)))
                .Bind(static opened => IO.lift(Opened(opened.ParseHeader()).Map(_ => opened))),
            (opened, read) => read(opened) switch {
                var result => Opened(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status))).Map(part => Painted(part, chosen.Layout, straight, canvas)),
            });
    }

    private static Fin<Unit> Opened(ReaderResult result)
        => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Header Header, ExrLayout Layout)> Chosen(Seq<Header> headers, Option<string> layer)
        => headers.Map(static (header, index) => (Index: index, Header: header))
            .Bind(part => toSeq(part.Header.Channels.ToLookup(static channel => channel.Name.LastIndexOf('.') is > 0 and var dot ? Some(channel.Name[..dot]) : None).OrderBy(static held => held.Key.IsSome))
                .Filter(held => layer.IsNone || held.Key == layer)
                .Choose(held => ExrLayout.Of(toSeq(held.Select(static channel => (channel.Name[(channel.Name.LastIndexOf('.') + 1)..], channel))).Strict()).Map(layout => (part.Index, part.Header, layout)))) switch {
                    var answering => answering.Find(static held => !held.Header.IsDeep)
                        .ToFin(answering.Head.Match(Some: static held => Fault.Of(ImagingReason.Unsupported, held.Header.Name), None: () => Fault.Of(ImagingReason.NoSamples, layer))),
                };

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

    private static Unit Painted(Part part, ExrLayout layout, bool straight, Memory2D<Vector4> canvas) {
        (PartLevel level, Box2i display) = (part.GetLevel(0, 0), part.Header.DisplayWindow);
        Part kept = new(
            new Header(PartType.Scanline, level.Region, layout.Channels.Map(static held => held.Kept), chromaticities: part.Header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, layout.Channels.Map(held => new ChannelBuffer(held.Kept.Name, held.Kept.PixelType, held.Samples(level))))],
            isComplete: true);
        InterleavedFloatImage samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept);
        (long left, long top) = ((long)level.Region.MinX - display.MinX, (long)level.Region.MinY - display.MinY);
        (int x, int y) = ((int)long.Clamp(left, 0, canvas.Width), (int)long.Clamp(top, 0, canvas.Height));
        (int width, int height) = ((int)long.Clamp(left + samples.Width - x, 0, canvas.Width - x), (int)long.Clamp(top + samples.Height - y, 0, canvas.Height - y));
        return Range(y, width > 0 ? height : 0).Iter(row => {
            Span<Vector4> line = canvas.Span.GetRowSpan(row).Slice(x, width);
            MemoryMarshal.Cast<float, Vector4>(samples.Data).Slice((int)(((row - top) * samples.Width) + x - left), width).CopyTo(line);
            Unassociated(straight ? line : []);
        });
    }

    private static Option<string> InteropOf(Header header)
        => toSeq(header.Attributes).Find(static attribute => attribute is { Name: InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data));
}

internal sealed record ExrLayout(Seq<(Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples)> Channels, bool Associated) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static Option<ExrLayout> Of(Seq<(string Name, Channel Channel)> channels)
        => channels.Map(static held => held.Name).ToFrozenSet(StringComparer.Ordinal) switch {
            var names when names.IsSupersetOf(["Y", "RY", "BY"]) && !names.Overlaps(["R", "G", "B"]) => new ExrLayout(channels.Map(static held => Renamed(held.Name, held.Channel)), Associated: true),
            _ => toSeq(channels.Choose(static held => s_roles.TryGetValue(held.Name, out (int Family, int Component) role) ? Some((role.Family, role.Component, held.Channel)) : None)
                .OrderBy(static row => row.Family).DistinctBy(static row => row.Component)) switch {
                    [] => None,
                    var filled => Placed(filled.Strict(), filled.Filter(static row => row.Component < 3) switch { [var lone] => Some(lone.Channel), _ => None }),
                },
        };

    private static ExrLayout Placed(Seq<(int Family, int Component, Channel Channel)> filled, Option<Channel> lone)
        => new(
            Seq(0, 1, 2, 3).Map(component => (filled.Find(row => row.Component == component).Map(static row => row.Channel) | lone.Filter(_ => component < 3)).Match(
                Some: channel => Renamed($"{component}", channel),
                None: () => Constant($"{component}", component is 3 ? Half.One : Half.Zero))).Strict(),
            filled.Exists(static row => row is { Family: 0, Component: 3 }));

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Renamed(string name, Channel channel)
        => (new Channel(name, channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear), level => level.GetChannel(channel.Name).Data);

    private static (Channel Kept, Func<PartLevel, ReadOnlySpan<byte>> Samples) Constant(string name, Half value)
        => (new Channel(name, PixelType.Half), level => MemoryMarshal.AsBytes(Enumerable.Repeat(value, (int)(level.Width * level.Height)).ToArray().AsSpan()));
}
