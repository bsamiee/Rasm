using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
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
                _ = colors.Iter((id, color) => table[id] = new Vector4(color, 1f));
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
                    .Select(static (Func<CancellationToken, ValueTask<WriterResult>> step, CancellationToken token) => step(token))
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
            PixelFrame frame = layer.Pixels;
            Action<ReadOnlySpan<Vector4>, int, Span<float>> lane = layer.Channels.Color ? Kernels.Lane<Associated> : Kernels.Lane<Straight>;
            int count = frame.Size.Width * (int)region.Height;
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(count * depth.SampleBytes);
            return [.. names.Map((name, component) => {
                lane(MemoryMarshal.Cast<float, Vector4>(frame.Block).Slice(frame.Size.Width * (region.MinY - frame.Origin.Y), count), component, samples.Span);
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

    private static IO<PixelFrame> Loaded(Stream stream, string path, Option<string> layer)
        => (from source in use(() => new StreamDataSource(stream, leaveOpen: true))
            from reader in use(() => ExrReader.OpenAsyncSource(source, s_whole))
            from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
            from chosen in IO.lift(Opened(parsed).Bind(_ => Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer)))
            let header = reader.GetHeader(chosen.Index)
            from extent in IO.lift(PixelExtent.Validated(int.CreateSaturating(header.DisplayWindow.Width), int.CreateSaturating(header.DisplayWindow.Height)))
            from frame in PixelFrame.Filled(extent, canvas =>
                chosen.Channels.Exists(static held => held is { Name: "RY" or "BY" } or { Channel.XSampling: not 1 } or { Channel.YSampling: not 1 })
                    ? Materialized(reader, chosen.Index, chosen.Channels, canvas)
                    : Streamed(reader, path, chosen.Index, chosen.Channels, canvas))
            select frame).Bracket();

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

    private static IO<Unit> Streamed(ExrReader parsed, string path, int part, Seq<(Channel Channel, string Name)> channels, Memory2D<Vector4> canvas)
        => from target in IO.lift(ExrTarget.Of(parsed.GetHeader(part), channels.Map(static held => held.Name), canvas))
           let layout = toSeq(parsed.GetHeader(part).Channels)
           let sizes = layout.Map(static channel => Storage(channel.PixelType).Bytes)
           let sources = channels.Map(held => layout.Map((channel, index) => (Channel: channel, Offset: sizes.Take(index).Fold(0, static (sum, size) => sum + size)))
               .Find(entry => entry.Channel == held.Channel).Map(static entry => (entry.Offset, Samples: Storage(entry.Channel.PixelType))).ToSeq()).Flatten().Strict()
           let stride = sizes.Fold(0, static (sum, size) => sum + size)
           let blocks = Enumerable.Range(0, parsed.GetNumBlocks(part)).Select(index => parsed.GetBlockInfo(part, index))
               .Where(static block => block is { LevelX: 0, LevelY: 0 }).Select(block => (block.BlockIndex, block.Region, Bytes: checked((int)(block.Region.Width * block.Region.Height * stride)))).ToArray()
           let largest = blocks.Aggregate(0, static (int most, (int BlockIndex, Box2i Region, int Bytes) block) => int.Max(most, block.Bytes))
           from painted in Kernels.Banded(
               blocks,
               from source in use(() => new StreamDataSource(File.OpenRead(path)))
               from reader in use(() => ExrReader.OpenSource(source, s_whole))
               from opened in IO.lift(() => Opened(reader.ParseHeader()))
               from bytes in use(() => MemoryOwner<byte>.Allocate(largest))
               select (Reader: reader, Bytes: bytes),
               (held, block) => Opened(held.Reader.DecodeBlock(part, block.BlockIndex, held.Bytes.Span[..block.Bytes])).Map(_ => Painted(target, block.Region, held.Bytes.Memory, sources, stride)))
           select painted;

    private static Unit Painted(ExrTarget target, Box2i region, ReadOnlyMemory<byte> block, Seq<(int Offset, (int Bytes, Action<ReadOnlySpan<byte>, Span<float>> Read) Samples)> sources, int stride)
        => target.Paint(region, (channel, row, column, samples) => {
            (int offset, (int bytes, Action<ReadOnlySpan<byte>, Span<float>> read)) = sources[channel];
            read(block.Span.Slice((((row * stride) + offset) * (int)region.Width) + (column * bytes), samples.Length * bytes), samples);
        });

    private static (int Bytes, Action<ReadOnlySpan<byte>, Span<float>> Read) Storage(PixelType type)
        => type switch { PixelType.Half => Storage<Half>(), PixelType.Float => Storage<float>(), _ => Storage<uint>() };

    private static (int Bytes, Action<ReadOnlySpan<byte>, Span<float>> Read) Storage<T>() where T : unmanaged, INumberBase<T>
        => (Unsafe.SizeOf<T>(), static (bytes, samples) => TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes), samples));

    private static IO<Unit> Materialized(ExrReader reader, int index, Seq<(Channel Channel, string Name)> channels, Memory2D<Vector4> canvas)
        => from read in IO.liftVAsync(environment => reader.ReadPartAsync(index, environment.Token))
           from part in IO.lift(Opened(read.Operation).Bind(_ => Optional(read.Value).ToFin(Fault.Of(ImagingReason.Refused, read.Status))))
           from level in IO.lift((part.GetLevel(0, 0) is FlatLevel flat ? Some(flat) : None).ToFin(Fault.Of(ImagingReason.Unsupported, part.Header.Name)))
           let kept = new Part(
               new Header(
                   PartType.Scanline, part.Header.DataWindow,
                   channels.Map(static held => new Channel(held.Name, held.Channel.PixelType, held.Channel.XSampling, held.Channel.YSampling, held.Channel.PerceptuallyLinear)),
                   displayWindow: part.Header.DisplayWindow, chromaticities: part.Header.Chromaticities),
               [new FlatLevel(0, 0, level.Region, channels.Map(held => level.GetChannel(held.Channel.Name) switch { var buffer => new ChannelBuffer(held.Name, buffer.PixelType, buffer.Data) }))],
               isComplete: true)
           let samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept)
           from target in IO.lift(ExrTarget.Of(part.Header, toSeq(samples.ChannelNames), canvas))
           from painted in IO.lift(() => target.Paint(part.Header.DataWindow, (int channel, int row, int column, Span<float> lane) =>
               samples.Data.Slice(((row * samples.Width) + column) * samples.Channels, lane.Length * samples.Channels).AsSpan2D(lane.Length, samples.Channels).GetColumn(channel).CopyTo(lane)))
           select painted;

    private sealed record ExrTarget(Memory2D<Vector4> Canvas, Box2i Display, Seq<(int Component, int Channel)> Lanes, Action<Span<Vector4>> Finished) {
        public static Fin<ExrTarget> Of(Header header, Seq<string> names, Memory2D<Vector4> canvas)
            => Rows(names).ToFin(Fault.Of(ImagingReason.NoSamples, header.Name)).Map(layout => {
                ExrTarget target = new(canvas, header.DisplayWindow, layout.Rows, layout.Associated && InteropOf(header) != InteropData ? Unassociated : s_kept);
                canvas.Span.Clear();
                Rectangle placed = target.Visible(header.DataWindow);
                canvas.Span.Slice(placed.Top, placed.Left, placed.Height, placed.Width).Fill(layout.Rows.Exists(static row => row.Component is 3) ? Vector4.Zero : Vector4.UnitW);
                return target;
            });

        public Unit Paint(Box2i region, Action<int, int, int, Span<float>> read) {
            Rectangle visible = Visible(region);
            (int row, int column) = ((int)((long)Display.MinY - region.MinY + visible.Top), (int)((long)Display.MinX - region.MinX + visible.Left));
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(visible.Width);
            return Range(0, visible.Height).Iter(y => {
                Span<Vector4> line = Canvas.Span.GetRowSpan(visible.Top + y).Slice(visible.Left, visible.Width);
                Lanes.Iter(lane => {
                    read(lane.Channel, row + y, column, samples.Span);
                    samples.Span.CopyTo(MemoryMarshal.Cast<Vector4, float>(Canvas.Span.GetRowSpan(visible.Top + y).Slice(visible.Left, visible.Width)).AsSpan2D(visible.Width, 4).GetColumn(lane.Component));
                });
                Finished(line);
            });
        }

        private Rectangle Visible(Box2i region) {
            (long left, long top) = ((long)region.MinX - Display.MinX, (long)region.MinY - Display.MinY);
            (int x, int y) = ((int)long.Clamp(left, 0, Canvas.Width), (int)long.Clamp(top, 0, Canvas.Height));
            return Rectangle.FromLTRB(x, y, (int)long.Clamp(left + region.Width, x, Canvas.Width), (int)long.Clamp(top + region.Height, y, Canvas.Height));
        }

        private static Option<string> InteropOf(Header header)
            => toSeq(header.Attributes).Find(static attribute => attribute is { Name: InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data));
    }
}
