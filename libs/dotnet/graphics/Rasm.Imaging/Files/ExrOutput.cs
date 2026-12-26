using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Traversals;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrOutput {
    private sealed record ExrLayerPlan(ExrLayer<PixelFrame> Source, OutputDepth Depth, Seq<Channel> Channels, bool Colored, Option<AlphaConvention> Conversion) {
        internal static ExrLayerPlan Of(ExrLayer<PixelFrame> source, OutputDepth colorDepth) {
            bool colored = source is { Channels.Alpha.IsSome: true, Pixels.Content: PixelContent.Colors };
            OutputDepth depth = colored ? colorDepth : OutputDepth.Float32;
            PixelType type = source is { Channels.Names.Count: 1, Pixels.Content: PixelContent.Values, Pixels.UInt32Samples.IsSome: true } ? PixelType.UInt
                : depth == OutputDepth.Float16 ? PixelType.Half : PixelType.Float;
            Option<AlphaConvention> conversion = source.Channels.Alpha.Bind(target => source.Pixels.Content switch {
                PixelContent.Colors colors => colors.Alpha != target ? Some(colors.Alpha == AlphaConvention.Opaque ? colors.Alpha : target) : None,
                PixelContent.Values => None,
            });
            return new ExrLayerPlan(source, depth, source.Channels.Names.Map(name => new Channel(source.Name.Match(layer => $"{layer}.{name}", () => name), type)).Strict(),
                colored, conversion);
        }

        internal void Pack(Box2i region, int origin, List<ChannelBuffer> channels) {
            int width = Source.Pixels.Size.Width;
            int rows = (int)region.Height;
            int top = region.MinY - origin;
            int count = width * rows;
            int offset = width * top;
            using MemoryOwner<Vector4> converted = MemoryOwner<Vector4>.Allocate(Conversion.IsSome ? count : 0);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(count);
            using MemoryOwner<byte> bytes = MemoryOwner<byte>.Allocate(count * Depth.SampleBytes);
            Conversion.Iter(alpha => alpha.Convert(MemoryMarshal.Cast<float, Vector4>(Source.Pixels.Block).Slice(offset, count), converted.Span));
            Channels.AsIterable().Iter((channel, component) => {
                if (channel.PixelType is PixelType.UInt) {
                    Source.Pixels.UInt32Samples.IfNone(default(ReadOnlyMemory2D<uint>)).Span.Slice(top, 0, rows, width).CopyTo(MemoryMarshal.Cast<byte, uint>(bytes.Span));
                } else {
                    ReadOnlySpan<float> block = Conversion.IsSome ? MemoryMarshal.Cast<Vector4, float>(converted.Span) : Source.Pixels.Block.Slice(4 * offset, 4 * count);
                    block.AsSpan2D(count, 4).GetColumn(component).CopyTo(samples.Span);
                    Depth.Encode(samples.Span, bytes.Span);
                }

                channels.Add(new ChannelBuffer(channel.Name, channel.PixelType, bytes.Span));
            });
        }
    }

    internal static IO<Unit> Write(ImageFile.Exr file, FileMetadata metadata, Stream stream)
        => from canvas in IO.lift(
                from floating in Fault.Unless(file.Depth.Levels.IsNone, ImagingReason.Unsupported, file.Depth)
                from held in ImageFile.Canvas(file.Layers.Map(static layer => layer.Pixels))
                from linear in Fault.Unless(held.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, held.Encoding)
                select held)
           let groups = file.Multipart ? file.Layers.Map(static layer => Seq(layer)) : Seq(file.Layers)
           let first = metadata with { Fields = metadata.Fields.AddOrUpdateRange(file.Fields.ToSeq()) }
           from parts in IO.lift(groups.Map((layers, index) => (layers, header: index switch { 0 => first, _ => metadata }))
               .Traverse(part => Planned(file, part.layers, canvas.Encoding, part.header)).As())
           from output in Write(stream, file.Multipart, parts.Map(static part => part.Header),
               writer => Store(writer, Enumerable.Range(0, parts.Count), (part, region, buffers) =>
                   parts[part].Layers.Iter(layer => layer.Pack(region, parts[part].Header.DataWindow.MinY, buffers))))
           select output;

    internal static IO<Unit> Write(Stream stream, bool multipart, Seq<Header> headers, Func<ExrWriter, IO<Unit>> store)
        => IO.lift(() => new StreamDataSink(stream, stream.Position, leaveOpen: true)).Using(sink =>
            IO.lift(() => ExrWriter.OpenAsyncSink(sink, new WriterOptions(forceMultipart: multipart))).Using(writer =>
                from added in IO.lift(() => headers.Iter(header => ignore(writer.AddPart(header))))
                from begun in Written(writer.BeginAsync)
                from stored in store(writer)
                from ended in Written(writer.EndAsync)
                select ended));

    private static Fin<(Header Header, Seq<ExrLayerPlan> Layers)> Planned(
        ImageFile.Exr file, Seq<ExrLayer<PixelFrame>> sources, Option<ColorEncoding> encoding, FileMetadata metadata)
        => from sized in sources.Traverse(source => Fault.Unless(source.Channels.Names.Count is >= 1 and <= 4, ImagingReason.Range, source.Channels.Names)).As()
           let frame = sources[0].Pixels
           from aligned in Fault.Unless(sources.ForAll(layer => layer.Pixels.Window == frame.Window), ImagingReason.Mismatch, sources.Map(static layer => layer.Pixels.Window))
           from layers in Try.lift(() => sources.Map(layer => ExrLayerPlan.Of(layer, file.Depth)).Strict()).Run()
               .MapFail(error => Fault.Contextualize(error, ImagingReason.Refused, sources.Map(static layer => layer.Name)))
           let colored = layers.Exists(static layer => layer.Colored)
           from matched in Fault.Unless(!colored || layers.ForAll(static layer => layer.Source.Channels.Alpha.IsNone || layer.Colored), ImagingReason.Mismatch,
               sources.Map(static layer => (layer.Name, layer.Pixels.Content)))
           from header in Try.lift(() => ExrHeader.Describe(
               layers.Bind(static layer => layer.Channels), file.Codec == ExrCompression.Pxr24 && !layers.ForAll(static layer => layer.Colored) ? Compression.ZIP : file.Codec.Method,
               ExrHeader.Window(frame.Origin, frame.Size, file.DisplayOrigin), ExrHeader.Window(default, frame.Extent, file.DisplayOrigin),
               file.Multipart ? sources[0].Name : None, encoding, colored, metadata)).Run()
               .MapFail(error => Fault.Contextualize(error, ImagingReason.Refused, sources.Map(static layer => layer.Name)))
           select (header, layers);

    internal static IO<Unit> Store(ExrWriter writer, IEnumerable<int> parts, Action<int, Box2i, List<ChannelBuffer>> pack) {
        (int Part, Box2i Region)[] blocks = [.. parts
            .SelectMany(part => Enumerable.Range(0, writer.GetNumBlocks(part)).Select(block => (part, writer.GetBlockInfo(part, block).Region)))];
        return Kernels.Ordered(blocks.Length, IO.lift(static () => new List<ChannelBuffer>()),
            (index, buffers) => {
                (int part, Box2i region) = blocks[index];
                buffers.Clear();
                pack(part, region, buffers);
            },
            async (index, buffers, token) => Written(await writer.WriteScanlineBlockAsync(blocks[index].Part, blocks[index].Region.MinY, buffers, token).ConfigureAwait(false)));
    }

    private static IO<Unit> Written(Func<CancellationToken, ValueTask<WriterResult>> write)
        => IO.liftVAsync(environment => write(environment.Token)).Bind(static result => IO.lift(Written(result)));

    private static Fin<Unit> Written(WriterResult result)
        => Fault.Unless(result.IsSuccess, ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));
}
