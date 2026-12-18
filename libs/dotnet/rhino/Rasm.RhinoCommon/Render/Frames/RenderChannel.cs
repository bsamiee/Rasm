using System.Buffers;
using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RenderChannel {
    public sealed record Standard(RenderWindow.StandardChannels Channel) : RenderChannel;
    public sealed record Custom(Guid ChannelId, string Name, int PixelSize) : RenderChannel;

    // --- [IDENTITY]

    internal static Seq<Standard> Standards { get; } =
        toSeq(Enum.GetValues<RenderWindow.StandardChannels>()).Filter(static channel => channel is not RenderWindow.StandardChannels.None)
            .Map(static channel => new Standard(channel)).Strict();

    public Guid Id
        => this switch {
            Standard { Channel: var channel } => RenderWindow.ChannelId(channel),
            Custom { ChannelId: var id } => id,
        };

    public Seq<RenderWindow.StandardChannels> Components
        => this switch {
            Standard { Channel: RenderWindow.StandardChannels.None } or Custom => [],
            Standard { Channel: RenderWindow.StandardChannels.RGBA } =>
                [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue, RenderWindow.StandardChannels.Alpha],
            Standard { Channel: RenderWindow.StandardChannels.RGB } => [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue],
            Standard { Channel: RenderWindow.StandardChannels.NormalXYZ } =>
                [RenderWindow.StandardChannels.NormalX, RenderWindow.StandardChannels.NormalY, RenderWindow.StandardChannels.NormalZ],
            Standard { Channel: RenderWindow.StandardChannels.AlbedoRGB } =>
                [RenderWindow.StandardChannels.AlbedoRed, RenderWindow.StandardChannels.AlbedoGreen, RenderWindow.StandardChannels.AlbedoBlue],
            Standard { Channel: var channel } => [channel],
        };

    internal bool Wireframe
        => this is Standard {
            Channel: RenderWindow.StandardChannels.WireframePointsRGBA or RenderWindow.StandardChannels.WireframeIsocurvesRGBA
                or RenderWindow.StandardChannels.WireframeCurvesRGBA or RenderWindow.StandardChannels.WireframeAnnotationsRGBA,
        };

    internal int PixelBytes
        => this switch {
            Standard standard when standard.Wireframe => 4 * sizeof(float),
            Standard standard => standard.Components.Count * sizeof(float),
            Custom { PixelSize: var size } => size,
        };

    // --- [SAMPLES]

    internal static Fin<Memory2D<float>> Samples(RenderWindow.Channel channel, Rectangle region)
        => Exact(channel, region).Bind(read => Interleaved(region.Width, [read]));

    internal static Fin<Memory2D<float>> Exact(RenderWindow.Channel channel, Rectangle region)
        => from inside in Inside(region, channel.Width, channel.Height)
           let bytes = channel.PixelSize()
           from order in bytes switch {
               sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
               3 * sizeof(float) => ComponentOrders.RGB,
               4 * sizeof(float) => ComponentOrders.RGBA,
               var size => Fault.Of(RhinoReason.Unsupported, (channel.Id, size)),
           }
           from fits in Bounded(region, bytes, channel.Id)
           from read in Try.lift(() => Read(channel, region, bytes / sizeof(float), order)).Run()
           select read;

    internal static unsafe Fin<Memory2D<float>> Exact(Standard channel, rhino_channel_source source, Rectangle region)
        => from inside in Inside(region, int.MaxValue, int.MaxValue)
           let bytes = channel.PixelBytes
           from bounds in Bounded(region, bytes, channel)
           let width = (int)(bounds.Stride / sizeof(float))
           let data = GC.AllocateUninitializedArray<float>((int)(bounds.Bytes / sizeof(float)))
           from filled in Native.Value<byte>(channel, _ => Filled<float>(data, region, bytes, block => Received(source, block)))
           select new Memory2D<float>(data, region.Height, width);

    internal static Fin<Unit> Written(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => from inside in Inside(region, channel.Width, channel.Height)
           let bytes = channel.PixelSize()
           from lanes in Fault.Unless(
               pixels.Height == region.Height && (long)pixels.Width * sizeof(float) == (long)region.Width * bytes,
               RhinoReason.Mismatched, (channel.Id, region, pixels.Width, pixels.Height))
           from written in bytes switch {
               sizeof(float) => Try.lift(() => SetScalar(channel, region, pixels)).Run(),
               4 * sizeof(float) => Try.lift(() => SetRgba(channel, region, Flat(pixels))).Run(),
               _ => Fault.Of(RhinoReason.Unsupported, (channel.Id, bytes)),
           }
           select unit;

    internal static Fin<Memory2D<float>> Interleaved(int width, Seq<Memory2D<float>> planes)
        => from first in planes.Head.ToFin(Fault.Of(RhinoReason.Missing, planes.Count))
           from valid in Fault.Unless(width > 0 && first.Height > 0 && (long)width * first.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, first.Height))
           from aligned in Fault.Unless(planes.ForAll(plane => plane.Height == first.Height && plane.Width > 0 && plane.Width % width is 0),
               RhinoReason.Invalid, planes.Map(static plane => (plane.Height, plane.Width)))
           let channels = planes.Sum(plane => (long)plane.Width / width)
           from pixels in channels switch {
               4 when planes.Count is 1 => Fin.Succ(first),
               1 or 3 or 4 => Woven(planes, width, first.Height, (int)channels),
               _ => Fault.Of(RhinoReason.Unsupported, channels),
           }
           select pixels;

    // --- [PIXELS]

    internal static unsafe Fin<Memory2D<byte>> Pixels(Custom channel, rhino_channel_source source, Rectangle region)
        => Block(channel, region, channel.PixelSize, None, pixels => Received(source, pixels), channel);

    internal static Fin<Unit> Pixels(Custom channel, rhino_channel_source source, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Send(source, region, channel.PixelSize, pixels, channel);

    internal static Fin<Unit> Pixels(Standard channel, rhino_channel_source source, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => Send(source, region, channel.PixelBytes, pixels, channel);

    internal static Fin<Memory2D<byte>> Blank(Custom channel, Rectangle region)
        => Bounded(region, channel.PixelSize, channel)
            .Map(bounds => new Memory2D<byte>(new byte[(int)bounds.Bytes], region.Height, (int)bounds.Stride));

    internal static Fin<Memory2D<byte>> Block(
        object subject, Rectangle region, int pixelBytes, Option<ReadOnlyMemory2D<byte>> seed, NativeEntry<rhino_pixels> fill, object held)
        => from valid in Fault.Unless(RenderRegion.Fits(region, new Size(int.MaxValue, int.MaxValue)) && pixelBytes > 0, RhinoReason.OutOfRange, (subject, region, pixelBytes))
           from bounds in Bounded(region, pixelBytes, subject)
           let data = GC.AllocateUninitializedArray<byte>((int)bounds.Bytes)
           let block = new Memory2D<byte>(data, region.Height, (int)bounds.Stride)
           from seeded in seed.Traverse(source => Fault.Unless(source.Height == block.Height && source.Width == block.Width,
               RhinoReason.Mismatched, (subject, source.Width, source.Height))
               .Map(_ => Seeded(source, block))).As()
           from filled in Native.Value<byte>(subject, _ => Filled<byte>(data, region, pixelBytes, fill), held)
           select block;

    // --- [KERNELS]

    private static Fin<Unit> Inside(Rectangle region, int width, int height)
        => Fault.Unless(
            RenderRegion.Fits(region, new Size(width, height)),
            RhinoReason.OutOfRange, (region, width, height));

    private static Fin<(long Stride, long Bytes)> Bounded(Rectangle region, int pixelBytes, object subject) {
        long stride = (long)region.Width * pixelBytes;
        return Fault.Unless(pixelBytes > 0 && stride <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (subject, region, pixelBytes))
            .Map(_ => (stride, stride * region.Height));
    }

    private static unsafe Fin<Unit> Send<T>(rhino_channel_source source, Rectangle region, int pixelBytes, ReadOnlyMemory2D<T> pixels, object subject) where T : unmanaged
        => from inside in Inside(region, int.MaxValue, int.MaxValue)
           from bounds in Bounded(region, pixelBytes, subject)
           from matches in Fault.Unless(pixels.Height == region.Height && (long)pixels.Width * sizeof(T) == bounds.Stride,
               RhinoReason.Mismatched, (subject, region, pixels.Width, pixels.Height))
           from written in Native.Value<byte>(subject, _ => Filled(Flat(pixels).Span, region, pixelBytes, block => Sent(source, block)))
           select unit;

    private static Memory2D<float> Read(RenderWindow.Channel channel, Rectangle region, int lanes, ComponentOrders order) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(region.Width * lanes * region.Height));
        channel.GetValues(region, region.Width * lanes * sizeof(float), order, ref samples);
        return new Memory2D<float>(samples, region.Height, region.Width * lanes);
    }

    private static Unit SetScalar(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels) {
        toSeq(Enumerable.Range(0, region.Height)).Iter(row =>
            toSeq(Enumerable.Range(0, region.Width)).Iter(column => channel.SetValue(region.X + column, region.Y + row, pixels.Span[row, column])));
        return unit;
    }

    private static unsafe Unit SetRgba(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory<float> pixels) {
        using MemoryHandle pinned = pixels.Pin();
        channel.SetValues(region, region.Size, new PixelBuffer((nint)pinned.Pointer));
        return unit;
    }

    private static ReadOnlyMemory<T> Flat<T>(ReadOnlyMemory2D<T> pixels) => pixels.TryGetMemory(out ReadOnlyMemory<T> flat) ? flat : Copied(pixels);

    private static T[] Copied<T>(ReadOnlyMemory2D<T> pixels) {
        T[] copied = GC.AllocateUninitializedArray<T>(checked((int)pixels.Length));
        pixels.Span.CopyTo(copied);
        return copied;
    }

    private static Unit Seeded(ReadOnlyMemory2D<byte> source, Memory2D<byte> block) {
        source.Span.CopyTo(block.Span);
        return unit;
    }

    private static unsafe rhino_status Received(rhino_channel_source source, rhino_pixels* pixels) => HostNative.rhino_channel_read(&source, pixels);

    private static unsafe rhino_status Sent(rhino_channel_source source, rhino_pixels* pixels) => HostNative.rhino_channel_write(&source, pixels);

    private static unsafe rhino_status Filled<T>(ReadOnlySpan<T> data, Rectangle region, int pixelBytes, NativeEntry<rhino_pixels> fill) where T : unmanaged {
        fixed (T* first = data) {
            rhino_pixels pixels = new() {
                data = first,
                length = (nuint)data.Length * (nuint)sizeof(T),
                stride = (nuint)region.Width * (nuint)pixelBytes,
                region = region,
                pixel_size = (uint)pixelBytes,
                bottom_up = false,
            };
            return fill(&pixels);
        }
    }

    private static Memory2D<float> Woven(Seq<Memory2D<float>> planes, int width, int height, int channels) {
        (Memory2D<float> Plane, int Count, int Lane)[] lanes = [.. planes.Bind(plane =>
            toSeq(Enumerable.Range(0, plane.Width / width)).Map(lane => (plane, plane.Width / width, lane)))];
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * height), height, 4 * width);
        _ = Parallel.For(0, height, row => {
            Span2D<float> target = pixels.Span.GetRowSpan(row).AsSpan2D(width, 4);
            CopiedLane(row, width, target, 0, lanes[0]);
            CopiedLane(row, width, target, 1, lanes[channels is 1 ? 0 : 1]);
            CopiedLane(row, width, target, 2, lanes[channels is 1 ? 0 : 2]);
            switch (channels) {
                case 4: CopiedLane(row, width, target, 3, lanes[3]); break;
                default: target.GetColumn(3).Fill(1f); break;
            }
        });
        return pixels;
    }

    private static void CopiedLane(int row, int width, Span2D<float> target, int at, (Memory2D<float> Plane, int Count, int Lane) source)
        => source.Plane.Span.GetRowSpan(row).AsSpan2D(width, source.Count).GetColumn(source.Lane).CopyTo(target.GetColumn(at));
}

public closed record ChannelRequest {
    public sealed record Automatic : ChannelRequest;
    public sealed record Listed(params Seq<Guid> Channels) : ChannelRequest;

    // --- [REQUESTS]

    private static Seq<RenderChannel> Filled { get; } = [
        new RenderChannel.Standard(RenderWindow.StandardChannels.RGBA), new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera),
        new RenderChannel.Standard(RenderWindow.StandardChannels.ObjectIds), new RenderChannel.Standard(RenderWindow.StandardChannels.MaterialIds),
    ];

    private static Seq<RenderWindow.StandardChannels> OnRequest { get; } =
        Seq(RenderWindow.StandardChannels.NormalXYZ, RenderWindow.StandardChannels.AlbedoRGB)
            .Bind(static channel => channel.Cons(new RenderChannel.Standard(channel).Components)).Strict();

    public Seq<Guid> Requested
        => this switch {
            Automatic => Filled.Map(static channel => channel.Id),
            Listed { Channels: var ids } => ids,
        };

    public bool Fills(RenderChannel channel)
        => (this, channel) switch {
            (Automatic, RenderChannel.Standard { Channel: var standard }) => !OnRequest.Exists(held => held == standard),
            (Automatic, RenderChannel.Custom) => false,
            (Listed { Channels: var ids }, RenderChannel.Standard or RenderChannel.Custom) => ids.Exists(id => id == channel.Id),
        };

    public static IO<ChannelRequest> Read(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, static settings =>
            use(Calls.Of(() => settings.RenderChannels)).Map(Decoded).Bracket());

    public static IO<Unit> Write(RenderSettingsSource source, ChannelRequest request)
        => RenderSettingsSource.Edit(source, RenderSettingsSource.Part(static settings => settings.RenderChannels, request.Steps));

    public static IO<Unit> Include(RenderSettingsSource source, params Seq<RenderChannel> channels)
        => Read(source).Bind(request => request.Added(channels)
            .Match(Some: next => Write(source, next), None: static () => unitIO));

    public static Step<RenderSettings> Including(params Seq<RenderChannel> channels)
        => RenderSettingsSource.Part(static settings => settings.RenderChannels,
            Step.Then<RenderChannels>(held => IO.lift(() => Decoded(held).Added(channels))
                .Bind(next => next.Match(Some: request => EditStage.InPlace<RenderChannels>().Apply(held, request.Steps), None: () => IO.pure(held)))));

    private Option<ChannelRequest> Added(Seq<RenderChannel> channels)
        => channels.ForAll(Fills) ? None : Some<ChannelRequest>(new Listed((Requested + channels.Map(static channel => channel.Id)).Distinct()));

    private static ChannelRequest Decoded(RenderChannels channels)
        => channels.Mode switch {
            RenderChannels.Modes.Custom => new Listed(toSeq(channels.CustomList)),
            RenderChannels.Modes.Automatic => new Automatic(),
        };

    private Seq<Step<RenderChannels>> Steps
        => this switch {
            Automatic => [
                Step.Set<RenderChannels, RenderChannels.Modes>(static channels => channels.Mode, static (channels, mode) => channels.Mode = mode, RenderChannels.Modes.Automatic),
            ],
            Listed { Channels: var ids } => [
                Step.Set<RenderChannels, Seq<Guid>>(static channels => toSeq(channels.CustomList), static (channels, listed) => channels.CustomList = [.. listed], ids),
                Step.Set<RenderChannels, RenderChannels.Modes>(static channels => channels.Mode, static (channels, mode) => channels.Mode = mode, RenderChannels.Modes.Custom),
            ],
        };
}

public sealed record FrameChannels(Seq<Guid> Requested, HashSet<Guid> Available, Option<Guid> Shown) {
    public bool Holds(RenderChannel channel) => Available.Contains(channel.Id);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GuideChannels {
    extension(GuideRole role) {
        public RenderChannel.Standard Channel
            => new(role.Map(
                depth: RenderWindow.StandardChannels.DistanceFromCamera,
                normal: RenderWindow.StandardChannels.NormalXYZ,
                albedo: RenderWindow.StandardChannels.AlbedoRGB,
                objectId: RenderWindow.StandardChannels.ObjectIds,
                materialId: RenderWindow.StandardChannels.MaterialIds));
    }

    extension(EffectChain stack) {
        public Seq<RenderChannel> Channels => stack.Needs.Guides.Map<RenderChannel>(static role => role.Channel).Distinct();
    }
}
