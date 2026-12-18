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
            Standard standard => standard.Components.Count * sizeof(float),
            Custom { PixelSize: var size } => size,
        };

    // --- [SAMPLES]

    internal static Fin<Memory2D<float>> Samples(RenderWindow.Channel channel, Rectangle region)
        => from inside in Inside(region, channel.Width, channel.Height)
           let bytes = channel.PixelSize()
           from order in bytes switch {
               sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
               3 * sizeof(float) => ComponentOrders.RGB,
               4 * sizeof(float) => ComponentOrders.RGBA,
               var size => Fault.Of(RhinoReason.Unsupported, (channel.Id, size)),
           }
           from read in Try.lift(() => Read(channel, region, bytes / sizeof(float), order)).Run()
           from widened in Interleaved(region.Width, [read])
           select widened;

    internal static Fin<Unit> Written(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => from inside in Inside(region, channel.Width, channel.Height)
           from lanes in Fault.Unless(
               pixels.Height == region.Height && pixels.Width == (long)region.Width * (channel.PixelSize() / sizeof(float)),
               RhinoReason.Mismatched, (channel.Id, region, pixels.Width, pixels.Height))
           from written in Try.lift(() => Set(channel, region, Flat(pixels))).Run()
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

    internal static unsafe Fin<Unit> Pixels(Custom channel, rhino_channel_source source, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Block(channel, region, channel.PixelSize, Some(pixels), block => Sent(source, block), channel).Map(static _ => unit);

    internal static Fin<Memory2D<byte>> Block(
        object subject, Rectangle region, int pixelBytes, Option<ReadOnlyMemory2D<byte>> seed, NativeEntry<rhino_pixels> fill, object held)
        => from valid in Fault.Unless(RenderRegion.Fits(region, new Size(int.MaxValue, int.MaxValue)) && pixelBytes > 0, RhinoReason.OutOfRange, (subject, region, pixelBytes))
           let stride = (long)region.Width * pixelBytes
           from bounded in Fault.Unless(stride <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (subject, region, pixelBytes))
           let data = GC.AllocateUninitializedArray<byte>((int)(stride * region.Height))
           let block = new Memory2D<byte>(data, region.Height, (int)stride)
           from seeded in seed.Traverse(source => Fault.Unless(source.Height == block.Height && source.Width == block.Width,
               RhinoReason.Mismatched, (subject, source.Width, source.Height))
               .Map(_ => Seeded(source, block))).As()
           from filled in Native.Value<byte>(subject, _ => Filled(data, region, pixelBytes, fill), held)
           select block;

    // --- [KERNELS]

    private static Fin<Unit> Inside(Rectangle region, int width, int height)
        => Fault.Unless(
            RenderRegion.Fits(region, new Size(width, height)),
            RhinoReason.OutOfRange, (region, width, height));

    private static Memory2D<float> Read(RenderWindow.Channel channel, Rectangle region, int lanes, ComponentOrders order) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(region.Width * lanes * region.Height));
        channel.GetValues(region, region.Width * lanes * sizeof(float), order, ref samples);
        return new Memory2D<float>(samples, region.Height, region.Width * lanes);
    }

    private static unsafe Unit Set(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory<float> pixels) {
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

    private static unsafe rhino_status Filled(byte[] data, Rectangle region, int pixelBytes, NativeEntry<rhino_pixels> fill) {
        fixed (byte* first = data) {
            rhino_pixels pixels = new() {
                data = first,
                length = (nuint)data.Length,
                stride = (nuint)region.Width * (nuint)pixelBytes,
                region = region,
                pixel_size = (uint)pixelBytes,
                bottom_up = false,
            };
            return fill(&pixels);
        }
    }

    private static Memory2D<float> Woven(Seq<Memory2D<float>> planes, int width, int height, int channels) {
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * height), height, 4 * width);
        _ = Parallel.For(0, height, row => {
            Span2D<float> target = pixels.Span.GetRowSpan(row).AsSpan2D(width, 4);
            int offset = 0;
            foreach (Memory2D<float> plane in planes) {
                Span2D<float> source = plane.Span.GetRowSpan(row).AsSpan2D(width, plane.Width / width);
                for (int channel = 0; channel < source.Width; ++channel)
                    source.GetColumn(channel).CopyTo(target.GetColumn(offset++));
            }

            if (channels is 1) {
                target.GetColumn(0).CopyTo(target.GetColumn(1));
                target.GetColumn(0).CopyTo(target.GetColumn(2));
            }

            if (channels < 4) target.GetColumn(3).Fill(1f);
        });
        return pixels;
    }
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
