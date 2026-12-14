using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DocumentLayer {
    private DocumentLayer(string name, float opacity, bool visible) => (Name, Opacity, Visible) = (name, opacity, visible);

    public string Name { get; }
    public float Opacity { get; }
    public bool Visible { get; }

    public sealed record Raster(string Name, PixelFrame Frame, BlendingMode Mode, float Opacity, bool Visible) : DocumentLayer(Name, Opacity, Visible) {
        public Option<PixelFrame> Mask { get; init; }
    }

    public sealed record Folder(string Name, Option<BlendingMode> Mode, float Opacity, bool Visible, bool Open, Seq<DocumentLayer> Children) : DocumentLayer(Name, Opacity, Visible);
}

public abstract partial record ImageFile {
    public sealed record Document : ImageFile {
        private const TiffTag ImageSourceData = (TiffTag)37724;
        private static readonly uint s_signature = BinaryPrimitives.ReadUInt32BigEndian("8BIM"u8);
        private static readonly Encoding s_macRoman = CodePagesEncodingProvider.Instance.GetEncoding(10000) ?? throw new UnreachableException("Mac Roman missing from CodePagesEncodingProvider");
        private static readonly FrozenDictionary<OutputDepth, (uint Layers, uint Transparency)> s_keys = new Dictionary<OutputDepth, (uint Layers, uint Transparency)> {
            [OutputDepth.UInt8] = (BinaryPrimitives.ReadUInt32BigEndian("Layr"u8), BinaryPrimitives.ReadUInt32BigEndian("MTrn"u8)),
            [OutputDepth.UInt16] = (BinaryPrimitives.ReadUInt32BigEndian("Lr16"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt16"u8)),
            [OutputDepth.Float32] = (BinaryPrimitives.ReadUInt32BigEndian("Lr32"u8), BinaryPrimitives.ReadUInt32BigEndian("Mt32"u8)),
        }.ToFrozenDictionary();
        private static readonly Seq<TiffFieldInfo> s_sourceField = [
            new(ImageSourceData, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2, TiffType.UNDEFINED, FieldBit.Custom, okToChange: true, passCount: true, "ImageSourceData"),
        ];
        private static readonly Seq<(short Id, int Component)> s_colorChannels = [(-1, 3), (0, 0), (1, 1), (2, 2)];
        private static readonly Seq<(short Id, ReadOnlyMemory<byte> Data)> s_groupChannels = s_colorChannels.Map(static channel => (channel.Id, new ReadOnlyMemory<byte>(new byte[sizeof(ushort)]))).Strict();

        private readonly (OutputDepth Depth, uint Layers, uint Transparency) _format;
        private readonly Option<ColorEncoding> _encoding;
        private readonly Seq<DocumentLayer> _layers;
        private readonly PixelFrame _canvas;
        private readonly PixelFrame _merged;

        private Document((OutputDepth Depth, uint Layers, uint Transparency) format, Option<ColorEncoding> encoding, Seq<DocumentLayer> layers, PixelFrame canvas, PixelFrame merged)
            => (_format, _encoding, _layers, _canvas, _merged) = (format, encoding, layers, canvas, merged);

        private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

        public static IO<Document> From(OutputDepth depth, Option<ColorEncoding> encoding, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render)
            => from keys in IO.lift(s_keys.TryGetValue(depth, out (uint Layers, uint Transparency) format)
                ? Fin.Succ(format)
                : Fault.Of(ImagingReason.Unsupported, depth))
               from counted in IO.lift(Counted(layers) switch { var records => Fault.Unless(records <= 8000, ImagingReason.Oversize, records) })
               from canvas in IO.lift(Canvas(Rasters(layers).Bind(static raster => raster.Frame.Cons(raster.Mask.ToSeq())), windowed: true))
               let clear = new PixelPass.Image(new ImageSource.Frame(new PixelFrame(canvas.Origin, canvas.Size, canvas.Extent, static cleared => cleared.Clear())))
               from composite in render(Flatten(layers, clear, clear), canvas.Size)
               from matched in IO.lift(Fault.Unless(composite.Size == canvas.Size, ImagingReason.Mismatch, (composite.Size, canvas.Size)))
               select new Document(
                   (depth, keys.Layers, keys.Transparency), encoding, layers, canvas,
                   composite.Window == canvas.Window && composite.Extent == canvas.Extent
                       ? composite
                       : new PixelFrame(canvas.Origin, canvas.Size, canvas.Extent, block => composite.Block.CopyTo(block)));

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => IO.lift(Fin<byte[]> (environment) => SourceData(environment.Token)).Bind(block =>
                Strips<Vector4, Straight>(stream, _merged, _format.Depth, Compression.ADOBE_DEFLATE, metadata, [.. RgbFields(_encoding, metadata), (ImageSourceData, [block.Length, block])], s_sourceField));

        private static int Counted(Seq<DocumentLayer> layers)
            => layers.Sum(static layer => layer.Switch(raster: static _ => 1, folder: static folder => 2 + Counted(folder.Children)));

        private static Seq<DocumentLayer.Raster> Rasters(Seq<DocumentLayer> layers)
            => layers.Bind(static layer => layer.Switch(raster: static raster => Seq(raster), folder: static folder => Rasters(folder.Children)));

        private static PixelPass Flatten(Seq<DocumentLayer> layers, PixelPass backdrop, PixelPass clear)
            => layers.Filter(static layer => layer.Visible && layer.Opacity is not 0f).Fold(backdrop, (under, layer) => layer.Switch(
                (Under: under, Clear: clear),
                raster: static (state, raster) => raster.Mode.Composite(
                    state.Under,
                    new PixelPass.Image(new ImageSource.Frame(raster.Frame)),
                    raster.Opacity,
                    raster.Mask.Map(static plane => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some<PixelPass>(new PixelPass.Data(new ImageSource.Frame(plane))), Inverted: false)).ToSeq()),
                folder: static (state, folder) => folder.Mode.Match(
                    Some: mode => mode.Composite(state.Under, Flatten(folder.Children, state.Clear, state.Clear), folder.Opacity, []),
                    None: () => BlendingMode.Normal.Mixed(state.Under, Flatten(folder.Children, state.Under, state.Clear), folder.Opacity, []).IfNone(state.Under))));

        private Fin<byte[]> SourceData(CancellationToken token) {
            Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> records = Records(_layers, Channels(token)).Strict();
            Seq<ReadOnlyMemory<byte>> parts = records.Map(static record => new ReadOnlyMemory<byte>(record.Fields)) + records.Bind(static record => record.Data);
            long info = sizeof(short) + parts.Sum(static part => (long)part.Length);
            long layered = info + (info & 1);
            long size = (DataBlock.Length + (6 * sizeof(uint)) + layered + 3) & ~3L;
            return token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(size <= System.Array.MaxLength, ImagingReason.Oversize, size).Map(_ => Assembled());

            byte[] Assembled() {
                byte[] block = new byte[size];
                using MemoryStream stream = new(block);
                stream.Write([.. DataBlock, .. Words(s_signature, _format.Transparency, 0u, s_signature, _format.Layers, (uint)layered), .. Words((short)-records.Count)]);
                _ = parts.Iter(void (ReadOnlyMemory<byte> part) => stream.Write(part.Span));
                return block;
            }
        }

        private Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> Records(Seq<DocumentLayer> held, ILookup<DocumentLayer, (short Id, ReadOnlyMemory<byte> Data)> channels)
            => held.Bind(layer => layer.Switch(
                (Document: this, Channels: channels),
                raster: static (state, raster) => Seq(Record(
                    state.Document._canvas.Window, toSeq(state.Channels[raster]).Strict(), raster.Mode.BlendModeKey, raster.Opacity, raster.Visible, raster.Name, [],
                    raster.Mask.Map(_ => state.Document._canvas.Window))),
                folder: static (state, folder) => [
                    Record(Rectangle.Empty, s_groupChannels, BlendingMode.Normal.BlendModeKey, 1f, visible: true, "</Layer group>", [3u], None),
                    .. state.Document.Records(folder.Children, state.Channels),
                    Record(
                        Rectangle.Empty, s_groupChannels, folder.Mode.IfNone(BlendingMode.Normal).BlendModeKey, folder.Opacity, folder.Visible,
                        folder.Name, [folder.Open ? 1u : 2u, s_signature, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(BinaryPrimitives.ReadUInt32BigEndian("pass"u8))], None),
                ]));

        private ILookup<DocumentLayer, (short Id, ReadOnlyMemory<byte> Data)> Channels(CancellationToken token)
            => Rasters(_layers).AsEnumerable().Distinct<DocumentLayer>(ReferenceEqualityComparer.Instance).Cast<DocumentLayer.Raster>()
                .SelectMany(static raster => s_colorChannels.Map(channel => (Layer: raster, raster.Frame, channel.Id, channel.Component)) + raster.Mask.Map(mask => (Layer: raster, Frame: mask, Id: (short)-2, Component: 3)).ToSeq())
                .AsParallel().AsOrdered().Select(plane => (plane.Layer, plane.Id, Data: Encoded(plane.Frame, plane.Component, token))).AsSequential()
                .ToLookup(static coded => (DocumentLayer)coded.Layer, static coded => (coded.Id, coded.Data), (IEqualityComparer<DocumentLayer>)ReferenceEqualityComparer.Instance);

        private static (byte[] Fields, Seq<ReadOnlyMemory<byte>> Data) Record(
            Rectangle bounds, Seq<(short Id, ReadOnlyMemory<byte> Data)> channels, uint mode, float opacity, bool visible, string name, Seq<uint> section, Option<Rectangle> mask) {
            static byte[] Edges(Rectangle rectangle) => Words(rectangle.Top, rectangle.Left, rectangle.Bottom, rectangle.Right);
            ReadOnlySpan<byte> pascal = s_macRoman.GetBytes(name) switch { var bytes => bytes.AsSpan(0, int.Min(bytes.Length, byte.MaxValue)) };
            ReadOnlySpan<byte> unicode = MemoryMarshal.AsBytes(name.AsSpan());
            byte[] extra = [
                .. mask.Match<byte[]>(Some: static window => [.. Words(20u), .. Edges(window), .. Words(0u)], None: static () => Words(0u)), .. Words(0u),
                (byte)pascal.Length, .. pascal, .. new byte[~pascal.Length & 3],
                .. Words(s_signature, BinaryPrimitives.ReadUInt32BigEndian("luni"u8), (uint)((sizeof(uint) + unicode.Length + 3) & ~3), (uint)name.Length), .. unicode, .. new byte[-unicode.Length & 3],
                .. section.IsEmpty ? [] : Words<uint>([s_signature, BinaryPrimitives.ReadUInt32BigEndian("lsct"u8), (uint)(sizeof(uint) * section.Count), .. section]),
            ];
            return ([
                .. Edges(bounds), .. Words((ushort)channels.Count), .. channels.Bind(static channel => toSeq((byte[])[.. Words(channel.Id), .. Words((uint)channel.Data.Length)])),
                .. Words(s_signature, mode), byte.CreateSaturating(float.Round(opacity * byte.MaxValue, MidpointRounding.ToEven)), 0, (byte)((visible ? 8 : 10) + (section.IsEmpty ? 0 : 16)), 0,
                .. Words((uint)extra.Length), .. extra,
            ], channels.Map(static channel => channel.Data));
        }

        private static byte[] Words<T>(params ReadOnlySpan<T> words) where T : unmanaged => MemoryMarshal.AsBytes(words).ToArray();

        private ReadOnlyMemory<byte> Encoded(PixelFrame frame, int component, CancellationToken token) {
            (int count, int band) = (frame.Size.Width * frame.Size.Height, 1 << 16);
            using MemoryStream output = new();
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(band);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(band * _format.Depth.SampleBytes);
            output.Write([2, 0]);
            using (ZLibStream zlib = new(output, CompressionLevel.Optimal, leaveOpen: true))
                toSeq(Enumerable.Sequence(0, count - 1, band)).TakeWhile(_ => !token.IsCancellationRequested).Iter(first => {
                    Span<float> lane = samples.Span[..int.Min(band, count - first)];
                    Span<byte> bytes = encoded.Span[..(lane.Length * _format.Depth.SampleBytes)];
                    frame.Block.Slice(4 * first, 4 * lane.Length).AsSpan2D(lane.Length, 4).GetColumn(component).CopyTo(lane);
                    _format.Depth.Encode(lane, bytes);
                    _format.Depth.ToBigEndian(bytes);
                    zlib.Write(bytes);
                });
            return output.GetBuffer().AsMemory(0, (int)output.Length);
        }
    }
}
