using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ExrPlanes {
    public static IO<Unit> Write(Stream stream, PixelExtent extent, Seq<(string Name, ExrChannels Channels)> planes, FileMetadata metadata,
        Func<Func<int, Func<ReadOnlySpan2D<float>>, IO<Unit>>, IO<Unit>> produce) {
        Box2i window = ExrHeader.Window(default, extent, default);
        Seq<(Header Header, Seq<Channel> Channels)> parts = planes.Map((plane, index) => {
            Seq<Channel> channels = plane.Channels.Names.Map(name => new Channel($"{plane.Name}.{name}", PixelType.Float)).Strict();
            return (ExrHeader.Describe(channels, Compression.ZIP, window, window, plane.Name, None, colored: false, index is 0 ? metadata : FileMetadata.Empty), channels);
        }).Strict();
        return ExrOutput.Write(stream, multipart: true, parts.Map(static part => part.Header), writer => produce((plane, samples) =>
            ExrOutput.Store(writer, [plane], (part, region, buffers) => {
                int rows = (int)region.Height;
                int width = extent.Width;
                using MemoryOwner<float> lane = MemoryOwner<float>.Allocate(width * rows);
                parts[part].Channels.AsIterable().Iter((channel, component) => {
                    ReadOnlySpan2D<float> source = samples();
                    int stride = source.Width / width;
                    for (int row = 0; row < rows; row++)
                        source.GetRowSpan(region.MinY + row).AsSpan2D(width, stride).GetColumn(component).CopyTo(lane.Span.Slice(row * width, width));
                    buffers.Add(new ChannelBuffer(channel.Name, channel.PixelType, MemoryMarshal.AsBytes(lane.Span)));
                });
            })));
    }
}
