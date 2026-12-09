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
using CommunityToolkit.HighPerformance.Helpers;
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
        private static readonly uint s_passThrough = BinaryPrimitives.ReadUInt32BigEndian("pass"u8);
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

        private readonly OutputDepth _depth;
        private readonly Option<ColorEncoding> _encoding;
        private readonly Seq<DocumentLayer> _layers;
        private readonly PixelFrame _canvas;
        private readonly PixelFrame _merged;

        private Document(OutputDepth depth, Option<ColorEncoding> encoding, Seq<DocumentLayer> layers, PixelFrame canvas, PixelFrame merged) =>
            (this._depth, this._encoding, this._layers, this._canvas, this._merged) = (depth, encoding, layers, canvas, merged);

        private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

        public static IO<Document> From(OutputDepth depth, Option<ColorEncoding> encoding, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render) =>
            from known in IO.lift(Fault.Unless(s_keys.ContainsKey(depth), ImagingReason.Unsupported, depth))
            from counted in IO.lift(Counted(layers) switch { var records => Fault.Unless(records <= 8000, ImagingReason.Oversize, records) })
            from canvas in IO.lift(Canvas(Rasters(layers).Bind(static raster => raster.Frame.Cons(raster.Mask.ToSeq())), windowed: true))
            let clear = new PixelPass.Image(new ImageSource.Frame(new PixelFrame(canvas.Origin, canvas.Size, canvas.Extent, static cleared => cleared.Clear())))
            from composite in render(Flatten(layers, clear, clear), canvas.Size)
            from matched in IO.lift(Fault.Unless(composite.Size == canvas.Size, ImagingReason.Mismatch, (composite.Size, canvas.Size)))
            select new Document(depth, encoding, layers, canvas, new PixelFrame(canvas.Origin, canvas.Size, canvas.Extent, block => composite.Block.CopyTo(block)));

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) =>
            from block in IO.lift(Fin<byte[]> (environment) => SourceData(environment.Token))
            from written in Scanlines(stream, _merged, _depth, alpha: true, metadata, [.. RgbFields(_depth, _encoding, metadata), (ImageSourceData, [block.Length, block])], s_sourceField)
            select written;

        private static int Counted(Seq<DocumentLayer> layers) =>
            layers.Fold(0, static (sum, layer) => sum + layer.Switch(raster: static _ => 1, folder: static folder => 2 + Counted(folder.Children)));

        private static Seq<DocumentLayer.Raster> Rasters(Seq<DocumentLayer> layers) =>
            layers.Bind(static layer => layer.Switch(raster: static raster => Seq(raster), folder: static folder => Rasters(folder.Children)));

        private static PixelPass Flatten(Seq<DocumentLayer> layers, PixelPass backdrop, PixelPass clear) =>
            layers.Filter(static layer => layer.Visible && layer.Opacity is not 0f).Fold(backdrop, (under, layer) => layer.Switch(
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
            Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> records = Records(_layers, token).Strict();
            long info = records.Fold((long)sizeof(short), static (sum, record) => record.Data.Fold(sum + record.Fields.Length, static (total, data) => total + data.Length));
            long layered = info + (info & 1);
            long size = (DataBlock.Length + (6 * sizeof(uint)) + layered + 3) & ~3L;
            return token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(size <= System.Array.MaxLength, ImagingReason.Oversize, size).Map(_ => {
                byte[] block = new byte[size];
                using BinaryWriter writer = new(new MemoryStream(block));
                writer.Write(DataBlock);
                Tag(writer, s_keys[_depth].Transparency, 0);
                Tag(writer, s_keys[_depth].Layers, layered);
                writer.Write((short)-records.Count);
                foreach (byte[] fields in records.Map(static record => record.Fields))
                    writer.Write(fields);
                foreach (ReadOnlyMemory<byte> channel in records.Bind(static record => record.Data))
                    writer.Write(channel.Span);
                return block;
            });
        }

        private Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> Records(Seq<DocumentLayer> held, CancellationToken token) =>
            held.Bind(layer => layer.Switch(
                (Document: this, Token: token),
                raster: static (state, raster) => Seq(Record(
                    state.Document._canvas.Window, state.Document.Channels(raster, state.Token), raster.Mode.BlendModeKey, raster.Opacity, raster.Visible, group: false, raster.Name, [],
                    raster.Mask.Map(_ => state.Document._canvas.Window))),
                folder: static (state, folder) => [
                    Record(Rectangle.Empty, s_groupChannels, BlendingMode.Normal.BlendModeKey, 1f, visible: true, group: true, "</Layer group>", [3], None),
                    .. state.Document.Records(folder.Children, state.Token),
                    Record(
                        Rectangle.Empty, s_groupChannels, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(BlendingMode.Normal.BlendModeKey), folder.Opacity, folder.Visible, group: true,
                        folder.Name, [folder.Open ? 1u : 2u, s_signature, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(s_passThrough)], None),
                ]));

        private Seq<(short Id, ReadOnlyMemory<byte> Data)> Channels(DocumentLayer.Raster raster, CancellationToken token) {
            (PixelFrame Frame, int Component)[] sources = [.. s_colorChannels.Map(channel => (raster.Frame, channel.Component)), .. raster.Mask.Map(static mask => (mask, 3)).ToSeq()];
            byte[][] planes = new byte[sources.Length][];
            ParallelHelper.For(0, sources.Length, new ChannelAction(_depth, sources, planes, token));
            return (s_colorChannels.Map(static channel => channel.Id) + raster.Mask.Map(static _ => (short)-2).ToSeq())
                .Map((id, plane) => (id, new ReadOnlyMemory<byte>(planes[plane])))
                .Strict();
        }

        private static (byte[] Fields, Seq<ReadOnlyMemory<byte>> Data) Record(
            Rectangle bounds, Seq<(short Id, ReadOnlyMemory<byte> Data)> channels, uint mode, float opacity, bool visible, bool group, string name, Seq<uint> section, Option<Rectangle> mask) {
            static void Edges(BinaryWriter into, Rectangle rectangle) => Seq(rectangle.Top, rectangle.Left, rectangle.Bottom, rectangle.Right).Iter(into.Write);
            byte[] pascal = s_macRoman.GetBytes(name);
            int named = int.Min(pascal.Length, byte.MaxValue);
            int unicode = (sizeof(uint) + (sizeof(char) * name.Length) + 3) & ~3;
            byte[] extra = Written(fields => {
                fields.Write(mask.IsSome ? 20u : 0u);
                foreach (Rectangle window in mask.ToSeq()) {
                    Edges(fields, window);
                    fields.Write(0u);
                }
                fields.Write(0u);
                fields.Write((byte)named);
                fields.Write(pascal, 0, named);
                fields.Write(new byte[(4 - ((1 + named) & 3)) & 3]);
                Tag(fields, BinaryPrimitives.ReadUInt32BigEndian("luni"u8), unicode);
                fields.Write((uint)name.Length);
                fields.Write(Encoding.Unicode.GetBytes(name));
                fields.Write(new byte[unicode - sizeof(uint) - (sizeof(char) * name.Length)]);
                if (!section.IsEmpty)
                    Tag(fields, BinaryPrimitives.ReadUInt32BigEndian("lsct"u8), sizeof(uint) * section.Count);
                foreach (uint word in section)
                    fields.Write(word);
            });
            return (Written(writer => {
                Edges(writer, bounds);
                writer.Write((ushort)channels.Count);
                foreach ((short id, ReadOnlyMemory<byte> data) in channels) {
                    writer.Write(id);
                    writer.Write((uint)data.Length);
                }
                writer.Write(s_signature);
                writer.Write(mode);
                writer.Write([byte.CreateSaturating(float.Round(opacity * byte.MaxValue, MidpointRounding.ToEven)), 0, (byte)((visible ? 8 : 10) + (group ? 16 : 0)), 0]);
                writer.Write((uint)extra.Length);
                writer.Write(extra);
            }), channels.Map(static channel => channel.Data));
        }

        private static byte[] Written(Action<BinaryWriter> write) {
            using MemoryStream bytes = new();
            using (BinaryWriter writer = new(bytes, Encoding.UTF8, leaveOpen: true))
                write(writer);
            return bytes.ToArray();
        }

        private static void Tag(BinaryWriter writer, uint key, long length) {
            writer.Write(s_signature);
            writer.Write(key);
            writer.Write((uint)length);
        }

        private readonly struct ChannelAction(OutputDepth depth, (PixelFrame Frame, int Component)[] sources, byte[][] planes, CancellationToken token) : IAction {
            public void Invoke(int i) {
                (PixelFrame frame, int component) = sources[i];
                using MemoryStream output = new();
                using SpanOwner<float> samples = SpanOwner<float>.Allocate(frame.Size.Width);
                using SpanOwner<byte> encoded = SpanOwner<byte>.Allocate(frame.Size.Width * depth.SampleBytes);
                output.Write([2, 0]);
                using (ZLibStream zlib = new(output, CompressionLevel.Optimal, leaveOpen: true)) {
                    for (int y = 0; y < frame.Size.Height && !token.IsCancellationRequested; y++) {
                        MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(y)).AsSpan2D(frame.Size.Width, 4).GetColumn(component).CopyTo(samples.Span);
                        depth.Encode(samples.Span, encoded.Span);
                        depth.ToBigEndian(encoded.Span);
                        zlib.Write(encoded.Span);
                    }
                }
                planes[i] = output.ToArray();
            }
        }
    }
}
