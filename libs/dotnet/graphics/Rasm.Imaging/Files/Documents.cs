using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DocumentLayer {
    private DocumentLayer(string name, float opacity, bool visible) => (Name, Opacity, Visible) = (name, opacity, visible);

    public string Name { get; }
    public float Opacity { get; }
    public bool Visible { get; }

    public sealed record Raster(string Name, PixelFrame Frame, BlendingMode Mode, float Opacity, bool Visible) : DocumentLayer(Name, Opacity, Visible) {
        public Option<PixelFrame> Mask { get; init; }
    }

    public sealed record Folder(string Name, Option<BlendingMode> Mode, float Opacity, bool Visible, bool Open, Seq<DocumentLayer> Children) : DocumentLayer(Name, Opacity, Visible);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Documents {
    private const short MaskChannel = -2;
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

    private static ReadOnlySpan<byte> DataBlock => "Adobe Photoshop Document Data Block\0"u8;

    public static IO<ImageFile.Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render)
        => from keys in IO.lift(s_keys.TryGetValue(depth, out (uint Layers, uint Transparency) format)
            ? Fin.Succ(format)
            : Fault.Of(ImagingReason.Unsupported, depth))
           let records = Counted(layers)
           from counted in IO.lift(Fault.Unless(records <= 8000, ImagingReason.Oversize, records))
           from canvas in IO.lift(ImageFile.Canvas(Rasters(layers).Bind(static raster => raster.Frame.Cons(raster.Mask.ToSeq())), windowed: true))
           let content = new PixelContent.Colors(AlphaConvention.Associated, canvas.Encoding)
           let clear = PixelPass.Of(new PixelFrame(canvas.Frame.Origin, canvas.Frame.Size, canvas.Frame.Extent, content, static cleared => cleared.Clear()))
           from composite in render(Flatten(layers, clear, clear), canvas.Frame.Size)
           from matched in IO.lift(Fault.Unless(composite.Size == canvas.Frame.Size, ImagingReason.Mismatch, (composite.Size, canvas.Frame.Size)))
           select new ImageFile.Document((depth, keys.Layers, keys.Transparency), layers, composite.Placed(canvas.Frame.Origin, canvas.Frame.Extent).As(composite.Content.Encoded(canvas.Encoding)));

    public static IO<Unit> Written(ImageFile.Document file, FileMetadata metadata, Stream stream)
        => from block in IO.lift(Fin<byte[]> (environment) => SourceData(file, environment.Token))
           from fields in IO.lift(TiffFiles.RgbFields(file.Merged.Content.Encoding, metadata))
           from written in TiffFiles.Strips(stream, file.Merged, file.Format.Depth, 4, Compression.ADOBE_DEFLATE, metadata, fields.Add((ImageSourceData, [block.Length, block])), s_sourceField)
           select written;

    private static int Counted(Seq<DocumentLayer> layers)
        => layers.Sum(static layer => layer switch { DocumentLayer.Raster => 1, DocumentLayer.Folder folder => 2 + Counted(folder.Children) });

    private static Seq<DocumentLayer.Raster> Rasters(Seq<DocumentLayer> layers)
        => layers.Bind(static layer => layer switch { DocumentLayer.Raster raster => Seq(raster), DocumentLayer.Folder folder => Rasters(folder.Children) });

    private static PixelPass Flatten(Seq<DocumentLayer> layers, PixelPass backdrop, PixelPass clear)
        => layers.Filter(static layer => layer.Visible && layer.Opacity is not 0f).Fold(backdrop, (under, layer) => layer switch {
            DocumentLayer.Raster raster => raster.Mode.Composite(
                under,
                PixelPass.Of(raster.Frame),
                raster.Opacity,
                raster.Mask.Map(static plane => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(PixelPass.Of(plane.As(new PixelContent.Values()))), Inverted: false)).ToSeq()),
            DocumentLayer.Folder folder => Grouped(folder, under, clear),
        });

    private static PixelPass Grouped(DocumentLayer.Folder folder, PixelPass under, PixelPass clear)
        => folder.Mode.Match(
            Some: mode => mode.Composite(under, Flatten(folder.Children, clear, clear), folder.Opacity, []),
            None: () => BlendingMode.Normal.Mixed(under, Flatten(folder.Children, under, clear), folder.Opacity, []).IfNone(under));

    private static Fin<byte[]> SourceData(ImageFile.Document file, CancellationToken token) {
        Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> records = Records(file.Layers, Channels(file, token)).Strict();
        Seq<ReadOnlyMemory<byte>> parts = records.Map(static record => new ReadOnlyMemory<byte>(record.Fields)) + records.Bind(static record => record.Data);
        long info = sizeof(short) + parts.Sum(static part => (long)part.Length);
        long layered = info + (info & 1);
        long size = (DataBlock.Length + 6 * sizeof(uint) + layered + 3) & ~3L;
        return token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(size <= System.Array.MaxLength, ImagingReason.Oversize, size).Map(_ => Assembled());

        byte[] Assembled() {
            byte[] block = new byte[size];
            using MemoryStream stream = new(block);
            stream.Write([.. DataBlock, .. Words(s_signature, file.Format.Transparency, 0u, s_signature, file.Format.Layers, (uint)layered), .. Words((short)-records.Count)]);
            _ = parts.Iter(void (ReadOnlyMemory<byte> part) => stream.Write(part.Span));
            return block;
        }
    }

    private static Seq<(byte[] Fields, Seq<ReadOnlyMemory<byte>> Data)> Records(Seq<DocumentLayer> held, ILookup<DocumentLayer, (short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> channels)
        => held.Bind(layer => layer switch {
            DocumentLayer.Raster raster => Seq(Drawn(raster, toSeq(channels[raster]).Strict())),
            DocumentLayer.Folder folder => [
                Record(Rectangle.Empty, s_groupChannels, BlendingMode.Normal.BlendModeKey, 1f, visible: true, "</Layer group>", [3u], None),
                .. Records(folder.Children, channels),
                Record(
                    Rectangle.Empty, s_groupChannels, folder.Mode.IfNone(BlendingMode.Normal).BlendModeKey, folder.Opacity, folder.Visible,
                    folder.Name, [folder.Open ? 1u : 2u, s_signature, folder.Mode.Map(static mode => mode.BlendModeKey).IfNone(BinaryPrimitives.ReadUInt32BigEndian("pass"u8))], None),
            ],
        });

    private static (byte[] Fields, Seq<ReadOnlyMemory<byte>> Data) Drawn(DocumentLayer.Raster raster, Seq<(short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> planes)
        => Record(
            planes[0].Window, planes.Map(static plane => (plane.Id, plane.Data)), raster.Mode.BlendModeKey, raster.Opacity, raster.Visible, raster.Name, [],
            planes.Find(static plane => plane.Id is MaskChannel).Map(static plane => plane.Window));

    private static ILookup<DocumentLayer, (short Id, Rectangle Window, ReadOnlyMemory<byte> Data)> Channels(ImageFile.Document file, CancellationToken token)
        => Rasters(file.Layers).AsEnumerable().Distinct<DocumentLayer>(ReferenceEqualityComparer.Instance).Cast<DocumentLayer.Raster>()
            .SelectMany(static raster => {
                Rectangle window = Trimmed(raster.Frame);
                return s_colorChannels.Map(channel => (Layer: raster, raster.Frame, Window: window, channel.Id, channel.Component))
                    + raster.Mask.Map(mask => (Layer: raster, Frame: mask, Window: Trimmed(mask), Id: MaskChannel, Component: 3)).ToSeq();
            })
            .AsParallel().AsOrdered().Select(plane => (plane.Layer, plane.Id, plane.Window, Data: Encoded(file.Format.Depth, plane.Frame, plane.Window, plane.Component, token))).AsSequential()
            .ToLookup(static coded => coded.Layer, static coded => (coded.Id, coded.Window, coded.Data), (IEqualityComparer<DocumentLayer>)ReferenceEqualityComparer.Instance);

    private static (byte[] Fields, Seq<ReadOnlyMemory<byte>> Data) Record(
        Rectangle bounds, Seq<(short Id, ReadOnlyMemory<byte> Data)> channels, uint mode, float opacity, bool visible, string name, Seq<uint> section, Option<Rectangle> mask) {
        static byte[] Edges(Rectangle rectangle) => Words(rectangle.Top, rectangle.Left, rectangle.Bottom, rectangle.Right);
        byte[] bytes = s_macRoman.GetBytes(name);
        ReadOnlySpan<byte> pascal = bytes.AsSpan(0, int.Min(bytes.Length, byte.MaxValue));
        ReadOnlySpan<byte> unicode = Encoding.Unicode.GetBytes(name);
        byte[] extra = [
            .. mask.Match(Some: static window => [.. Words(20u), .. Edges(window), .. Words(0u)], None: static () => Words(0u)), .. Words(0u),
            (byte)pascal.Length, .. pascal, .. new byte[~pascal.Length & 3],
            .. Words(s_signature, BinaryPrimitives.ReadUInt32BigEndian("luni"u8), (uint)((sizeof(uint) + unicode.Length + 3) & ~3), (uint)name.Length), .. unicode, .. new byte[-unicode.Length & 3],
            .. section.IsEmpty ? [] : Words([s_signature, BinaryPrimitives.ReadUInt32BigEndian("lsct"u8), (uint)(sizeof(uint) * section.Count), .. section]),
        ];
        return ([
            .. Edges(bounds), .. Words((ushort)channels.Count), .. channels.Bind(static channel => toSeq([.. Words(channel.Id), .. Words((uint)channel.Data.Length)])),
            .. Words(s_signature, mode), byte.CreateSaturating(float.Round(opacity * byte.MaxValue, MidpointRounding.ToEven)), 0, (byte)((visible ? 8 : 10) + (section.IsEmpty ? 0 : 16)), 0,
            .. Words((uint)extra.Length), .. extra,
        ], channels.Map(static channel => channel.Data));
    }

    private static byte[] Words<T>(params ReadOnlySpan<T> words) where T : unmanaged, IBinaryInteger<T> {
        byte[] bytes = new byte[Unsafe.SizeOf<T>() * words.Length];
        _ = toSeq(words.ToArray()).Map((word, at) => word.WriteLittleEndian(bytes, at * Unsafe.SizeOf<T>())).Strict();
        return bytes;
    }

    private static Rectangle Trimmed(PixelFrame frame)
        => toSeq(Enumerable.Range(0, frame.Size.Height).AsParallel().AsOrdered().Select(y => Bounds(frame, y)).Where(static row => row.Right > 0)).Strict() switch {
            [] => Rectangle.Empty,
            [var first, ..] rows => Rectangle.FromLTRB(
                frame.Origin.X + rows.Fold(first.Left, static (left, row) => int.Min(left, row.Left)), frame.Origin.Y + first.Y,
                frame.Origin.X + rows.Fold(first.Right, static (right, row) => int.Max(right, row.Right)), frame.Origin.Y + rows[^1].Y + 1),
        };

    private static (int Y, int Left, int Right) Bounds(PixelFrame frame, int y) {
        using SpanOwner<float> alpha = SpanOwner<float>.Allocate(frame.Size.Width);
        MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(y)).AsSpan2D(frame.Size.Width, 4).GetColumn(3).CopyTo(alpha.Span);
        return (y, alpha.Span.IndexOfAnyExcept(0f), alpha.Span.LastIndexOfAnyExcept(0f) + 1);
    }

    private static ReadOnlyMemory<byte> Encoded(OutputDepth depth, PixelFrame frame, Rectangle window, int component, CancellationToken token) {
        bool whole = depth == OutputDepth.UInt8;
        using MemoryStream output = new();
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(window.Width);
        using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(window.Width);
        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(window.Width * depth.SampleBytes);
        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(window.Width * depth.SampleBytes);
        output.Write([(byte)(window.IsEmpty ? 0 : whole ? 2 : 3), 0]);
        using (ZLibStream zlib = new(window.IsEmpty ? Stream.Null : output, CompressionLevel.Optimal, leaveOpen: true))
            toSeq(Range(window.Top - frame.Origin.Y, window.Height)).TakeWhile(_ => !token.IsCancellationRequested).Iter(y => {
                frame.Content.To(AlphaConvention.Straight)(frame.View.Span.GetRowSpan(y).Slice(window.Left - frame.Origin.X, window.Width), pixels.Span);
                MemoryMarshal.Cast<Vector4, float>(pixels.Span).AsSpan2D(window.Width, 4).GetColumn(component).CopyTo(samples.Span);
                depth.Encode(samples.Span, encoded.Span);
                Span<byte> row = (whole ? encoded.Memory : depth.Predicted(encoded.Memory, 1, scratch.Memory)).Span;
                depth.ToBigEndian(depth.Predictor is Predictor.HORIZONTAL ? row : []);
                zlib.Write(row);
            });
        return output.GetBuffer().AsMemory(0, (int)output.Length);
    }
}
