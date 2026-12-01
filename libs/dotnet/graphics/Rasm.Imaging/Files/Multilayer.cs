using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrChannels {
    public static readonly ExrChannels Rgb = new(["R", "G", "B"], color: true);
    public static readonly ExrChannels Rgba = new(["R", "G", "B", "A"], color: true);
    public static readonly ExrChannels Z = new(["Z"], color: false);
    public static readonly ExrChannels Xyz = new(["X", "Y", "Z"], color: false);
    public static readonly ExrChannels V = new(["V"], color: false);

    internal Seq<string> Names { get; }
    internal bool Color { get; }
}

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull;

public sealed class ChannelNaming(string beautyLayer, string depthLayer, string positionLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public static ChannelNaming Blender { get; } = new("Combined", "Depth", "Position", Matrix4x4.Identity, Matrix4x4.Identity);
    public static ChannelNaming Nuke { get; } =
        new("rgba", "z", "Pworld", Matrix4x4.Create(Vector4.UnitX, -Vector4.UnitZ, Vector4.UnitY, Vector4.UnitW), Matrix4x4.CreateScale(1f, 1f, -1f));

    public ExrLayer<TPixels> Beauty<TPixels>(TPixels beauty, bool alpha) where TPixels : notnull => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public ExrLayer<TPixels> Depth<TPixels>(TPixels distance) where TPixels : notnull => new(depthLayer, distance, ExrChannels.Z);

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera) =>
        new(positionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<PixelPass> Normals(string name, PixelPass normals, Option<Camera> view = default) =>
        new(name, new PixelPass.Point(normals, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp))), ExrChannels.Xyz);

    public static ExrLayer<PixelPass> Reciprocal(string name, PixelPass distance) => new(name, new PixelPass.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Z);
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
    public static Fin<PixelPass> Matte(PixelPass ids, Map<ushort, Vector3> colors) =>
        PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(PixelPass (size) => new PixelPass.Positional(ids, new PositionalOperation.Matte(
            new PixelPass.Data(new ImageSource.Frame(new PixelFrame(default, size, size, block => {
                Span<Vector4> table = MemoryMarshal.Cast<float, Vector4>(block);
                table.Clear();
                foreach ((ushort id, Vector3 color) in colors)
                    table[id] = new Vector4(color, 1f);
            }))))));

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, Option<Gamut> Gamut, bool Multipart) : ImageFile {
        private static readonly WriterOptions Unlimited = new(new WriterLimits(
            maximumParts: int.MaxValue, maximumChannelsPerPart: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumHeaderByteCount: long.MaxValue,
            maximumBlocksPerPart: int.MaxValue, maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue,
            maximumUncompressedBlockByteCount: int.MaxValue, maximumEncodedBlockByteCount: int.MaxValue));

        public override IO<Unit> Write(FileMetadata metadata, Stream stream, Option<SixLabors.ImageSharp.Configuration> configuration = default) =>
            from floating in IO.lift(Fault.Unless(Depth.Levels.IsNone, ImagingReason.Unsupported, Depth))
            from canvas in IO.lift(Canvas(Layers.Map(static layer => layer.Pixels), windowed: !Multipart))
            from image in IO.lift(() => new Image((Multipart ? Layers.Map(static layer => Seq(layer)) : [Layers]).Map(layers => Assembled(layers, canvas.Extent, metadata))))
                .Catch(static error => error.HasException<ArgumentException>(), error => IO.fail<Image>(Fault.Of(ImagingReason.Refused, Layers.Map(static layer => layer.Name), inner: error)))
            from result in IO.liftVAsync(environment => ExrFile.SaveToStreamAsync(image, stream, Unlimited, environment.Token))
            from written in IO.lift(result.IsSuccess ? Fin.Succ(unit) : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New)))
            select written;

        private Part Assembled(Seq<ExrLayer<PixelFrame>> layers, PixelExtent canvas, FileMetadata metadata) {
            Rectangle window = layers[0].Pixels.Window;
            Seq<ChannelBuffer> buffers = layers.Bind(Buffers).Strict();
            Seq<(string Name, string Text)> text = [
                ("capDate", metadata.Stamp),
                ("Software", metadata.Software),
                .. (layers.Exists(static layer => layer.Channels.Color) ? Gamut.Bind(static gamut => gamut.InteropId) : "data").Map(static id => (FileMetadata.InteropId, id)).ToSeq(),
                .. metadata.Fields.ToSeq().Map(static field => (field.Key, field.Value)),
            ];
            Header header = new Header(
                PartType.Scanline,
                new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                buffers.Map(static buffer => new Channel(buffer.Name, buffer.PixelType)),
                compression: Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Channels.Color) ? Compression.ZIP : Codec.Method,
                displayWindow: new Box2i(0, 0, canvas.Width - 1, canvas.Height - 1),
                name: Multipart ? layers[0].Name.ValueUnsafe() : null,
                chromaticities: Gamut.Filter(static gamut => gamut.InteropId.IsNone).Map(static gamut => new Chromaticities(
                    (float)gamut.Rgb.ChromaticityR.X, (float)gamut.Rgb.ChromaticityR.Y, (float)gamut.Rgb.ChromaticityG.X, (float)gamut.Rgb.ChromaticityG.Y,
                    (float)gamut.Rgb.ChromaticityB.X, (float)gamut.Rgb.ChromaticityB.Y, (float)gamut.Rgb.WhitePoint.Chromaticity.X, (float)gamut.Rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                attributes: text.Map(static attribute => new HeaderAttribute(attribute.Name, "string", Encoding.UTF8.GetBytes(attribute.Text))))
                .WithFloatAttribute("utcOffset", (float)-metadata.Created.Offset.TotalSeconds)
                .WithFloatAttribute("xDensity", (float)metadata.Density);
            return new Part(header, [new FlatLevel(0, 0, header.DataWindow, buffers)], isComplete: true);
        }

        private Seq<ChannelBuffer> Buffers(ExrLayer<PixelFrame> layer) {
            int count = layer.Pixels.Size.Width * layer.Pixels.Size.Height;
            bool half = layer.Channels.Color && Depth == OutputDepth.Float16;
            using SpanOwner<Vector4> associated = SpanOwner<Vector4>.Allocate(layer.Channels.Color ? count : 0);
            using SpanOwner<float> plane = SpanOwner<float>.Allocate(count);
            using SpanOwner<Half> halves = SpanOwner<Half>.Allocate(half ? count : 0);
            ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block);
            if (layer.Channels.Color) {
                Associated(pixels, associated.Span);
                pixels = associated.Span;
            }
            ReadOnlySpan2D<float> samples = MemoryMarshal.Cast<Vector4, float>(pixels).AsSpan2D(count, 4);
            ChannelBuffer[] buffers = new ChannelBuffer[layer.Channels.Names.Count];
            for (int component = 0; component < buffers.Length; component++) {
                string channel = layer.Channels.Names[component];
                samples.GetColumn(component).CopyTo(plane.Span);
                if (half)
                    TensorPrimitives.ConvertToHalf(plane.Span, halves.Span);
                buffers[component] = new ChannelBuffer(
                    layer.Name.Map(named => $"{named}.{channel}").IfNone(channel),
                    half ? PixelType.Half : PixelType.Float,
                    half ? MemoryMarshal.AsBytes(halves.Span) : MemoryMarshal.AsBytes(plane.Span));
            }
            return toSeq(buffers);
        }
    }
}
