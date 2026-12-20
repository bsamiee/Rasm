using System.Drawing;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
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

    internal static Standard Rgba { get; } = new(RenderWindow.StandardChannels.RGBA);
    public static Seq<Standard> Standards { get; } = toSeq(Enum.GetValues<RenderWindow.StandardChannels>())
        .Filter(static channel => channel is not RenderWindow.StandardChannels.None).Map(static channel => new Standard(channel)).Strict();

    internal Seq<Guid> ComponentIds => this is Custom ? [Id] : Components.Map(RenderWindow.ChannelId);

    internal Seq<Guid> Ids => Components.Count > 1 ? Id.Cons(ComponentIds) : ComponentIds;

    internal bool CoveredBy(HashSet<Guid> ids) => ids.Contains(Id) || (ComponentIds is { IsEmpty: false } parts && parts.ForAll(ids.Contains));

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

    public bool Wireframe
        => this is Standard {
            Channel: RenderWindow.StandardChannels.WireframePointsRGBA or RenderWindow.StandardChannels.WireframeIsocurvesRGBA
                or RenderWindow.StandardChannels.WireframeCurvesRGBA or RenderWindow.StandardChannels.WireframeAnnotationsRGBA,
        };

    public int PixelBytes
        => this switch {
            Standard standard when standard.Wireframe => 4 * sizeof(float),
            Standard standard => standard.Components.Count * sizeof(float),
            Custom { PixelSize: var size } => size,
        };

    // --- [SAMPLES]

    public static unsafe Fin<Memory2D<float>> Exact(RenderWindow.Channel channel, Rectangle region)
        => from inside in RenderRegion.Within(new Size(channel.Width, channel.Height), region)
           let bytes = channel.PixelSize()
           from order in bytes switch {
               sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
               3 * sizeof(float) => ComponentOrders.RGB,
               4 * sizeof(float) => ComponentOrders.RGBA,
               var size => Fault.Of(RhinoReason.Unsupported, (channel.Id, size)),
           }
           from read in Native.Available
               ? Block<float>(channel, region, bytes, None, block => Received(Borrowed(channel), block), channel)
               : Bounded(region, bytes, channel.Id).Bind(_ => Try.lift(() => Read(channel, region, bytes / sizeof(float), order)).Run())
           select read;

    internal static unsafe Fin<Memory2D<float>> Exact(Standard channel, rhino_channel_source source, Rectangle region)
        => Block<float>(channel, region, channel.PixelBytes, None, pixels => Received(source, pixels), channel);

    internal static unsafe PixelFrame Read(Standard channel, rhino_channel_source source, Rectangle region, PixelContent content, PixelExtent extent) {
        int bytes = channel.PixelBytes;
        int lanes = bytes / sizeof(float);
        int count = region.Width * region.Height;
        using MemoryOwner<float>? packed = lanes is 4 ? null : MemoryOwner<float>.Allocate(count * lanes);
        return new PixelFrame(default, extent, extent, content, packed is null ? Fill : target => {
            Fill(packed.Span);
            Span2D<float> samples = packed.Span.AsSpan2D(count, lanes);
            Span2D<float> rgba = target.AsSpan2D(count, 4);
            samples.GetColumn(0).CopyTo(rgba.GetColumn(0));
            samples.GetColumn(lanes is 1 ? 0 : 1).CopyTo(rgba.GetColumn(1));
            samples.GetColumn(lanes - 1).CopyTo(rgba.GetColumn(2));
            rgba.GetColumn(3).Fill(1f);
        });

        void Fill(Span<float> samples) => ignore(Filled<float>(samples.AsSpan2D(region.Height, region.Width * lanes), region, bytes,
            block => Received(source, block)).ToFin(channel, unit).ThrowIfFail());
    }

    public static unsafe Fin<Unit> Written(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => from inside in RenderRegion.Within(new Size(channel.Width, channel.Height), region)
           let bytes = channel.PixelSize()
           from lanes in Fault.Unless(
               pixels.Height == region.Height && (long)pixels.Width * sizeof(float) == (long)region.Width * bytes,
               RhinoReason.Mismatched, (channel.Id, region, pixels.Width, pixels.Height))
           from written in Native.Available ? Native.Value<Unit>(channel, _ => Filled(pixels.Span, region, bytes, block => Sent(Borrowed(channel), block)), channel) : bytes switch {
               sizeof(float) => Try.lift(() => SetScalar(channel, region, pixels)).Run(),
               4 * sizeof(float) => Try.lift(() => SetRgba(channel, region, pixels.Span)).Run(),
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
        => Block<byte>(channel, region, channel.PixelSize, None, pixels => Received(source, pixels), channel);

    internal static unsafe Fin<Unit> Pixels<T>(RenderChannel channel, rhino_channel_source source, Rectangle region, ReadOnlyMemory2D<T> pixels) where T : unmanaged
        => from bounds in Bounded(region, channel.PixelBytes, channel)
           from matches in Fault.Unless(pixels.Height == region.Height && (long)pixels.Width * sizeof(T) == bounds.Stride,
               RhinoReason.Mismatched, (channel, region, pixels.Width, pixels.Height))
           from written in Native.Value<Unit>(channel, _ => Filled(pixels.Span, region, channel.PixelBytes, block => Sent(source, block)))
           select unit;

    internal static Fin<Memory2D<byte>> Blank(Custom channel, Rectangle region)
        => Bounded(region, channel.PixelSize, channel)
            .Map(bounds => new Memory2D<byte>(new byte[(int)bounds.Bytes], region.Height, (int)bounds.Stride));

    internal static Fin<Memory2D<T>> Block<T>(
        object subject, Rectangle region, int pixelBytes, Option<ReadOnlyMemory2D<T>> seed, NativeEntry<rhino_pixels> fill, object held) where T : unmanaged
        => from bounds in Bounded(region, pixelBytes, subject)
           let width = (int)(bounds.Stride / sizeof(T))
           from aligned in Fault.Unless(seed.ForAll(source => source.Height == region.Height && source.Width == width), RhinoReason.Mismatched, (subject, region, width))
           let data = GC.AllocateUninitializedArray<T>((int)(bounds.Bytes / sizeof(T)))
           from filled in Native.Value<Unit>(subject, _ => {
               seed.Iter(source => source.Span.CopyTo(data));
               return Filled<T>(data.AsSpan2D(region.Height, width), region, pixelBytes, fill);
           }, held)
           select new Memory2D<T>(data, region.Height, width);

    // --- [KERNELS]

    private static Fin<(long Stride, long Bytes)> Bounded(Rectangle region, int pixelBytes, object subject) {
        long stride = (long)region.Width * pixelBytes;
        return Fault.Unless(pixelBytes > 0 && RenderRegion.Fits(region, new Size(int.MaxValue, int.MaxValue))
                && stride <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (subject, region, pixelBytes))
            .Map(_ => (stride, stride * region.Height));
    }

    private static Memory2D<float> Read(RenderWindow.Channel channel, Rectangle region, int lanes, ComponentOrders order) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(region.Width * lanes * region.Height));
        channel.GetValues(region, region.Width * lanes * sizeof(float), order, ref samples);
        return new Memory2D<float>(samples, region.Height, region.Width * lanes);
    }

    private static Unit SetScalar(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => toSeq(Range(0, region.Height)).Iter(row => toSeq(Range(0, region.Width)).Iter(column => channel.SetValue(region.X + column, region.Y + row, pixels.Span[row, column])));

    private static Unit SetRgba(RenderWindow.Channel channel, Rectangle region, ReadOnlySpan2D<float> pixels) {
        const int Bytes = 4 * sizeof(float);
        nuint pitch = Pitch(pixels);
        ReadOnlySpan2D<float> samples = pitch <= int.MaxValue && pitch % Bytes is 0 ? pixels : pixels.ToArray();
        Size resolution = new(checked((int)(Pitch(samples) / Bytes)), samples.Height);
        fixed (float* first = samples) channel.SetValues(region, resolution, new PixelBuffer((nint)first));
        return unit;
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(RenderWindow.Channel channel);

    private static unsafe rhino_channel_source Borrowed(RenderWindow.Channel channel) => new() { kind = rhino_channel_source_kind.channel, source = (void*)ConstPointer(channel) };

    private static unsafe rhino_status Received(rhino_channel_source source, rhino_pixels* pixels) => HostNative.rhino_channel_read(&source, pixels);

    private static unsafe rhino_status Sent(rhino_channel_source source, rhino_pixels* pixels) => HostNative.rhino_channel_write(&source, pixels);

    private static nuint Pitch<T>(ReadOnlySpan2D<T> data) where T : unmanaged
        => data.Height is 1 ? (nuint)data.Width * (nuint)sizeof(T) : (nuint)Unsafe.ByteOffset(ref data.DangerousGetReference(), ref data.DangerousGetReferenceAt(1, 0));

    private static unsafe rhino_status Filled<T>(ReadOnlySpan2D<T> data, Rectangle region, int pixelBytes, NativeEntry<rhino_pixels> fill) where T : unmanaged {
        nuint pitch = Pitch(data);
        fixed (T* first = data) {
            rhino_pixels pixels = new() {
                data = first,
                length = checked(pitch * (nuint)(data.Height - 1) + (nuint)data.Width * (nuint)sizeof(T)),
                stride = pitch,
                region = region,
                pixel_size = (uint)pixelBytes,
                bottom_up = false,
            };
            return fill(&pixels);
        }
    }

    private static Memory2D<float> Woven(Seq<Memory2D<float>> planes, int width, int height, int channels) {
        (Memory2D<float> Plane, int Count, int Lane)[] lanes = [.. from plane in planes
                                                               let count = plane.Width / width
                                                               from lane in toSeq(Range(0, count))
                                                               select (plane, count, lane)];
        Action<int, Span2D<float>> alpha = channels is 4
            ? (row, target) => CopiedLane(row, width, target, 3, lanes[3])
            : static (_, target) => target.GetColumn(3).Fill(1f);
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * height), height, 4 * width);
        _ = Parallel.For(0, height, row => {
            Span2D<float> target = pixels.Span.GetRowSpan(row).AsSpan2D(width, 4);
            CopiedLane(row, width, target, 0, lanes[0]);
            CopiedLane(row, width, target, 1, lanes[channels is 1 ? 0 : 1]);
            CopiedLane(row, width, target, 2, lanes[channels is 1 ? 0 : 2]);
            alpha(row, target);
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

    public Seq<Guid> Requested
        => this switch {
            Automatic => [RenderChannel.Rgba.Id, GuideRole.Depth.Channel.Id, GuideRole.ObjectId.Channel.Id, GuideRole.MaterialId.Channel.Id],
            Listed { Channels: var ids } => ids,
        };

    private Seq<RenderChannel.Standard> Standards => Requested.Map(static id => new RenderChannel.Standard(RenderWindow.StandardChannelForGuid(id)));

    internal int PixelBytes => RenderChannel.Rgba.Cons(Standards).Bind(static channel => channel.Components)
        .Distinct().Sum(static channel => new RenderChannel.Standard(channel).PixelBytes);

    private HashSet<Guid> Coverage => toHashSet(Requested + Standards.Bind(static standard => standard.ComponentIds));

    public bool Fills(RenderChannel channel) => channel.CoveredBy(Coverage);

    public static IO<ChannelRequest> Read(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, Read);

    internal static IO<ChannelRequest> Read(RenderSettings settings) => use(Calls.Of(() => settings.RenderChannels)).Map(Decoded).Bracket();

    public static IO<Unit> Write(RenderSettingsSource source, ChannelRequest request)
        => RenderSettingsSource.Edit(source, RenderSettingsSource.Part(static settings => settings.RenderChannels, request.Steps));

    public static IO<Unit> Include(RenderSettingsSource source, params Seq<RenderChannel> channels)
        => Read(source).Bind(held => held.Added(channels).Match(Some: request => Write(source, request), None: static () => unitIO));

    public static Step<RenderSettings> Including(params Seq<RenderChannel> channels)
        => RenderSettingsSource.Part(static settings => settings.RenderChannels, Step.Then<RenderChannels>(held =>
            EditStage.InPlace<RenderChannels>().Apply(held, Decoded(held).Added(channels).Map(static request => request.Steps).IfNone([]))));

    private Option<ChannelRequest> Added(Seq<RenderChannel> channels) {
        HashSet<Guid> available = Coverage;
        return channels.ForAll(channel => channel.CoveredBy(available)) ? None : Some<ChannelRequest>(new Listed((Requested + channels.Map(static channel => channel.Id)).Distinct()));
    }

    private static ChannelRequest Decoded(RenderChannels channels)
        => channels.Mode switch {
            RenderChannels.Modes.Custom => new Listed(toSeq(channels.CustomList)),
            RenderChannels.Modes.Automatic => new Automatic(),
        };

    private Seq<Step<RenderChannels>> Steps => this switch {
        Automatic => [Mode(RenderChannels.Modes.Automatic)],
        Listed { Channels: var ids } => [Step.Set<RenderChannels, Seq<Guid>>(static held => toSeq(held.CustomList), static (held, value) => held.CustomList = [.. value], ids),
            Mode(RenderChannels.Modes.Custom)],
    };

    private static Step<RenderChannels> Mode(RenderChannels.Modes mode) => Step.Set<RenderChannels, RenderChannels.Modes>(static held => held.Mode, static (held, value) => held.Mode = value, mode);
}

public sealed record FrameChannels(Seq<Guid> Requested, HashSet<Guid> Available, Option<Guid> Shown) {
    public static FrameChannels Of(Seq<Guid> channels, Option<Guid> shown = default) => new(channels, toHashSet(channels), shown);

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
        public Seq<RenderChannel> Channels => stack.Needs.RequestedGuides.Map<RenderChannel>(static role => role.Channel);
        internal bool Runs => stack.Effects.Exists(static effect => effect.Runs) || stack.Unread.Exists(static effect => effect.On && effect.Mix is not 0f);
    }
}
