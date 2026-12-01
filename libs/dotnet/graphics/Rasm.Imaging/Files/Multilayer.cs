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
using SixLabors.ImageSharp.PixelFormats;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[Union(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial class ExrChannels {
    private ExrChannels(Seq<string> names, bool color) => (Names, Color) = (names, color);
    public Seq<string> Names { get; }
    public bool Color { get; }

    [SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Standard : ExrChannels {
        public static readonly Standard Rgb = new(["R", "G", "B"], color: true);
        public static readonly Standard Rgba = new(["R", "G", "B", "A"], color: true);
        public static readonly Standard Z = new(["Z"], color: false);
        public static readonly Standard Xyz = new(["X", "Y", "Z"], color: false);
        public static readonly Standard V = new(["V"], color: false);
    }

    public sealed class Custom : ExrChannels {
        private Custom(Seq<string> names) : base(names, color: false) { }

        public static Fin<Custom> Validated(Seq<string> names) =>
            Fault.Unless(names.Count is >= 1 and <= 4 && names.Distinct().Count == names.Count && !names.Exists(string.IsNullOrWhiteSpace), ImagingReason.Range, names).Map(_ => new Custom(names));
    }
}

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull;

public sealed record ChannelNaming(string BeautyLayer, string DepthLayer, string PositionLayer, Matrix4x4 FromZUp, Matrix4x4 ViewAxes) {
    public static ChannelNaming Blender { get; } = new("Combined", "Depth", "Position", Matrix4x4.Identity, Matrix4x4.Identity);
    public static ChannelNaming Nuke { get; } =
        new("rgba", "z", "Pworld", new Matrix4x4(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f), Matrix4x4.CreateScale(1f, 1f, -1f));

    public ExrLayer<TPixels> Beauty<TPixels>(TPixels beauty, bool alpha) where TPixels : notnull => new(BeautyLayer, beauty, alpha ? ExrChannels.Standard.Rgba : ExrChannels.Standard.Rgb);

    public ExrLayer<TPixels> Depth<TPixels>(TPixels distance) where TPixels : notnull => new(DepthLayer, distance, ExrChannels.Standard.Z);

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera) =>
        new(PositionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, FromZUp)), ExrChannels.Standard.Xyz);

    public ExrLayer<PixelPass> Normals(string name, PixelPass normals, Option<Camera> view = default) =>
        new(name, new PixelPass.Point(normals, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * ViewAxes).IfNone(FromZUp))), ExrChannels.Standard.Xyz);

    public static ExrLayer<PixelPass> Reciprocal(string name, PixelPass distance) => new(name, new PixelPass.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Standard.Z);
}

[SmartEnum<string>]
public sealed partial class ExrCompression {
    public static readonly ExrCompression Uncompressed = new("none", Compression.None);
    public static readonly ExrCompression Rle = new("rle", Compression.RLE);
    public static readonly ExrCompression Zips = new("zips", Compression.ZIPS);
    public static readonly ExrCompression Zip = new("zip", Compression.ZIP);
    public static readonly ExrCompression Piz = new("piz", Compression.PIZ);
    public static readonly ExrCompression Pxr24 = new("pxr24", Compression.PXR24);
    public static readonly ExrCompression B44 = new("b44", Compression.B44);
    public static readonly ExrCompression B44A = new("b44a", Compression.B44A);
    public static readonly ExrCompression Dwaa = new("dwaa", Compression.DWAA);
    public static readonly ExrCompression Dwab = new("dwab", Compression.DWAB);
    public static readonly ExrCompression Htj2k256 = new("htj2k256", Compression.HTJ2K256);
    public static readonly ExrCompression Htj2k32 = new("htj2k32", Compression.HTJ2K32);

    internal Compression Method { get; }
}

public abstract partial record ImageFile {
    public static Fin<PixelPass> Matte(PixelPass ids, Map<ushort, Vector3> colors) =>
        PixelExtent.Validated(colors.Max.Map(static entry => entry.Key + 1).IfNone(1), 1).Map(size => (PixelPass)new PixelPass.Positional(ids, new PositionalOperation.Matte(
            new PixelPass.Image(new ImageSource.Frame(new PixelFrame(Point.Empty, size, size, block => {
                Span<Vector4> table = MemoryMarshal.Cast<float, Vector4>(block);
                table.Clear();
                foreach ((ushort id, Vector3 color) in colors)
                    table[id] = new Vector4(color, 1f);
            }))))));

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, Option<Gamut> Gamut, bool Multipart) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream, Option<SixLabors.ImageSharp.Configuration> configuration = default) =>
            from floating in IO.lift(Fault.Unless(Depth.Levels.IsNone, ImagingReason.Unsupported, Depth))
            from canvas in IO.lift(Canvas(Layers.Map(static layer => layer.Pixels), windowed: !Multipart))
            let attributes = (Seq((Name: "capDate", Text: metadata.Stamp), (Name: "Software", Text: metadata.Software))
                    + Gamut.Bind(static held => held.InteropId).Map(static id => (Name: FileMetadata.InteropId, Text: id)).ToSeq()
                    + metadata.Fields.ToSeq().Map(static field => (Name: field.Key, Text: field.Value)))
                .Map(static text => new HeaderAttribute(text.Name, "string", Encoding.UTF8.GetBytes(text.Text)))
            from image in IO.lift(() => new Image((Multipart ? Layers.Map(static layer => (layer.Name, Layers: Seq(layer))) : Seq((Name: Option<string>.None, Layers))).Map(part => Assembled(part.Name, part.Layers, canvas, attributes, metadata)).Strict()))
                .Catch(static error => error.HasException<ArgumentException>(), error => IO.fail<Image>(Fault.Of(ImagingReason.Refused, Layers.Map(static layer => layer.Name), inner: error)))
            from result in IO.liftVAsync(environment => ExrFile.SaveToStreamAsync(image, stream, cancellationToken: environment.Token))
            from written in IO.lift(result.IsSuccess ? Fin.Succ(unit) : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New)))
            select written;

        private Part Assembled(Option<string> name, Seq<ExrLayer<PixelFrame>> layers, PixelFrame canvas, Seq<HeaderAttribute> attributes, FileMetadata metadata) {
            Rectangle window = layers.Head.Map(static layer => layer.Pixels.Window).IfNone(canvas.Window);
            Seq<ChannelBuffer> buffers = layers.Bind(Buffers).Strict();
            Header header = new Header(
                PartType.Scanline,
                new Box2i(window.Left, window.Top, window.Right - 1, window.Bottom - 1),
                buffers.Map(static buffer => new Channel(buffer.Name, buffer.PixelType)),
                compression: Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Channels.Color) ? Compression.ZIP : Codec.Method,
                displayWindow: new Box2i(0, 0, canvas.Extent.Width - 1, canvas.Extent.Height - 1),
                name: name.ValueUnsafe(),
                chromaticities: Gamut.Map(static gamut => new Chromaticities(
                    (float)gamut.Rgb.ChromaticityR.X, (float)gamut.Rgb.ChromaticityR.Y, (float)gamut.Rgb.ChromaticityG.X, (float)gamut.Rgb.ChromaticityG.Y,
                    (float)gamut.Rgb.ChromaticityB.X, (float)gamut.Rgb.ChromaticityB.Y, (float)gamut.Rgb.WhitePoint.Chromaticity.X, (float)gamut.Rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
                attributes: attributes)
                .WithFloatAttribute("utcOffset", (float)-metadata.Created.Offset.TotalSeconds)
                .WithFloatAttribute("xDensity", (float)metadata.Density);
            return new Part(header, [new FlatLevel(0, 0, header.DataWindow, buffers)], isComplete: true);
        }

        private Seq<ChannelBuffer> Buffers(ExrLayer<PixelFrame> layer) {
            int count = layer.Pixels.Size.Width * layer.Pixels.Size.Height;
            bool colored = layer.Channels.Color;
            using SpanOwner<Vector4> associated = colored ? SpanOwner<Vector4>.Allocate(count) : default;
            ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block);
            if (colored) {
                PixelOperations<RgbaVector>.Instance.ToVector4(SixLabors.ImageSharp.Configuration.Default, MemoryMarshal.Cast<Vector4, RgbaVector>(pixels), associated.Span, PixelConversionModifiers.Premultiply);
                pixels = associated.Span;
            }
            ReadOnlySpan2D<float> samples = MemoryMarshal.Cast<Vector4, float>(pixels).AsSpan2D(count, 4);
            using SpanOwner<float> plane = SpanOwner<float>.Allocate(count);
            ChannelBuffer[] buffers = new ChannelBuffer[layer.Channels.Names.Count];
            for (int component = 0; component < buffers.Length; component++) {
                string channel = layer.Channels.Names[component];
                string name = layer.Name.Match(Some: named => $"{named}.{channel}", None: () => channel);
                samples.GetColumn(component).CopyTo(plane.Span);
                buffers[component] = colored && Depth == OutputDepth.Float16
                    ? Buffer<Half>(name, PixelType.Half, plane.Span)
                    : new ChannelBuffer(name, PixelType.Float, MemoryMarshal.AsBytes(plane.Span));
            }
            return toSeq(buffers);
        }

        private static ChannelBuffer Buffer<T>(string name, PixelType type, ReadOnlySpan<float> samples) where T : unmanaged, INumberBase<T> {
            using SpanOwner<T> stored = SpanOwner<T>.Allocate(samples.Length);
            TensorPrimitives.ConvertSaturating(samples, stored.Span);
            return new ChannelBuffer(name, type, MemoryMarshal.AsBytes(stored.Span));
        }
    }
}
