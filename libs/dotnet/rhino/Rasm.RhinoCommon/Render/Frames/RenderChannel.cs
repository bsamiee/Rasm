using System.Buffers;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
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
        toSeq(Enum.GetValues<RenderWindow.StandardChannels>()).Filter(static channel => channel is not RenderWindow.StandardChannels.None).Map(static channel => new Standard(channel)).Strict();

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

    internal int PixelBytes
        => this switch {
            Standard standard => standard.Components.Count * sizeof(float),
            Custom { PixelSize: var size } => size,
        };

    // --- [SAMPLES]

    internal static Fin<Memory2D<float>> Samples(RenderWindow.Channel channel, Rectangle region)
        => from inside in Inside(region, channel.Width, channel.Height)
           from order in channel.PixelSize() switch {
               sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
               3 * sizeof(float) => ComponentOrders.RGB,
               4 * sizeof(float) => ComponentOrders.RGBA,
               var size => Fault.Of(RhinoReason.Unsupported, (channel.Id, size)),
           }
           from read in Try.lift(() => Read(channel, region, channel.PixelSize() / sizeof(float), order)).Run()
           from widened in Interleaved([(read, region.Width)])
           select widened;

    internal static Fin<Unit> Written(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => from inside in Inside(region, channel.Width, channel.Height)
           from lanes in Fault.Unless(
               pixels.Height == region.Height && pixels.Width == (long)region.Width * (channel.PixelSize() / sizeof(float)),
               RhinoReason.Mismatched, (channel.Id, region, pixels.Width, pixels.Height))
           from written in Try.lift(() => Set(channel, region, Flat(pixels))).Run()
           select unit;

    internal static Fin<Memory2D<float>> Interleaved(Seq<(Memory2D<float> Samples, int Width)> planes)
        => planes switch {
            [{ Samples: var lone, Width: var width }] when lone.Width == 4L * width => lone,
            _ => from first in planes.Head.ToFin(Fault.Of(RhinoReason.Missing, planes.Count))
                 let height = first.Samples.Height
                 let width = first.Width
                 from aligned in Fault.Unless(
                     planes.ForAll(plane => (plane.Samples.Height, plane.Width) == (height, width)),
                     RhinoReason.Invalid, planes.Map(static plane => (plane.Samples.Height, plane.Width)))
                 from sized in Fault.Unless((long)width * height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, height))
                 let lanes = planes.Bind(static plane => toSeq(Enumerable.Range(0, plane.Samples.Width / plane.Width))
                     .Map(offset => new Lane(plane.Samples, offset, plane.Samples.Width / plane.Width))).Strict()
                 from drawn in lanes switch {
                     [var red, var green, var blue, var alpha] => Fin.Succ((Red: red, Green: green, Blue: blue, Alpha: alpha)),
                     [var red, var green, var blue] => (red, green, blue, Opaque(height)),
                     [var gray] => (gray, gray, gray, Opaque(height)),
                     _ => Fault.Of(RhinoReason.Unsupported, lanes.Count),
                 }
                 select Woven(drawn.Red, drawn.Green, drawn.Blue, drawn.Alpha, width),
        };

    // --- [PIXELS]

    internal static unsafe Fin<Memory2D<byte>> Pixels(Custom channel, rasm_rhino_channel_source source, Rectangle region)
        => Block(channel, region, channel.PixelSize, None, pixels => Received(source, pixels), channel);

    internal static unsafe Fin<Unit> Pixels(Custom channel, rasm_rhino_channel_source source, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Block(channel, region, channel.PixelSize, Some(pixels), block => Sent(source, block), channel).Map(static _ => unit);

    internal static Fin<Memory2D<byte>> Block(
        object subject, Rectangle region, int pixelBytes, Option<ReadOnlyMemory2D<byte>> seed, NativeEntry<rasm_rhino_pixels> fill, object held)
        => from valid in Fault.Unless(region is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && pixelBytes > 0, RhinoReason.OutOfRange, (subject, region, pixelBytes))
           let stride = (long)region.Width * pixelBytes
           from bounded in Fault.Unless(stride * region.Height <= System.Array.MaxLength, RhinoReason.OutOfRange, (subject, region, pixelBytes))
           let data = GC.AllocateUninitializedArray<byte>((int)(stride * region.Height))
           let block = new Memory2D<byte>(data, region.Height, (int)stride)
           from seeded in seed.Traverse(source => Fault.Unless(source.Height == block.Height && source.Width == block.Width, RhinoReason.Mismatched, (subject, source.Width, source.Height))
               .Map(_ => Seeded(source, block))).As()
           from filled in Native.Value<byte>(subject, _ => Filled(data, region, pixelBytes, fill), held)
           select block;

    // --- [KERNELS]

    private static Fin<Unit> Inside(Rectangle region, int width, int height)
        => Fault.Unless(
            region is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && (long)region.X + region.Width <= width && (long)region.Y + region.Height <= height,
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

    private static unsafe rasm_rhino_status Received(rasm_rhino_channel_source source, rasm_rhino_pixels* pixels) => HostNative.rasm_rhino_channel_read(&source, pixels);

    private static unsafe rasm_rhino_status Sent(rasm_rhino_channel_source source, rasm_rhino_pixels* pixels) => HostNative.rasm_rhino_channel_write(&source, pixels);

    private static unsafe rasm_rhino_status Filled(byte[] data, Rectangle region, int pixelBytes, NativeEntry<rasm_rhino_pixels> fill) {
        fixed (byte* first = data) {
            rasm_rhino_pixels pixels = new() {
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

    private static Lane Opaque(int height) => new(new Memory2D<float>([.. Enumerable.Repeat(1f, height)], height, 1), Offset: 0, Step: 0);

    private static Memory2D<float> Woven(Lane red, Lane green, Lane blue, Lane alpha, int width) {
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * red.Samples.Height), red.Samples.Height, 4 * width);
        ParallelHelper.For(0, pixels.Height, new Weaving(red, green, blue, alpha, pixels));
        return pixels;
    }

    private readonly record struct Lane(Memory2D<float> Samples, int Offset, int Step) {
        public ReadOnlySpan<float> Row(int y) => Samples.Span.GetRowSpan(y)[Offset..];
    }

    private readonly struct Weaving(Lane red, Lane green, Lane blue, Lane alpha, Memory2D<float> pixels) : IAction {
        public void Invoke(int i) {
            Span<Vector4> row = MemoryMarshal.Cast<float, Vector4>(pixels.Span.GetRowSpan(i));
            ReadOnlySpan<float> r = red.Row(i);
            ReadOnlySpan<float> g = green.Row(i);
            ReadOnlySpan<float> b = blue.Row(i);
            ReadOnlySpan<float> a = alpha.Row(i);
            for (int x = 0; x < row.Length; x++)
                row[x] = new Vector4(r[red.Step * x], g[green.Step * x], b[blue.Step * x], a[alpha.Step * x]);
        }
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
        Seq(RenderWindow.StandardChannels.NormalXYZ, RenderWindow.StandardChannels.AlbedoRGB).Bind(static channel => channel.Cons(new RenderChannel.Standard(channel).Components)).Strict();

    public Seq<Guid> Requested
        => this switch {
            Automatic => Filled.Map(static channel => channel.Id),
            Listed { Channels: var ids } => ids,
        };

    private RenderChannels.Modes Mode
        => this switch {
            Automatic => RenderChannels.Modes.Automatic,
            Listed => RenderChannels.Modes.Custom,
        };

    public bool Fills(RenderChannel channel)
        => (this, channel) switch {
            (Automatic, RenderChannel.Standard { Channel: var standard }) => !OnRequest.Exists(held => held == standard),
            (Automatic, RenderChannel.Custom) => false,
            (Listed { Channels: var ids }, RenderChannel.Standard or RenderChannel.Custom) => ids.Exists(id => id == channel.Id),
        };

    public static IO<ChannelRequest> Read(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, static scope =>
            use(Products.Of(() => scope.Settings.RenderChannels))
                .Map(static ChannelRequest (channels) => channels.Mode switch {
                    RenderChannels.Modes.Custom => new Listed(toSeq(channels.CustomList)),
                    RenderChannels.Modes.Automatic => new Automatic(),
                })
                .Bracket());

    public static IO<Unit> Write(RenderSettingsSource source, ChannelRequest request)
        => RenderSettingsSource.Edit(source, RenderSettingsSource.Part(static settings => settings.RenderChannels, [
            .. request switch {
                Automatic => Seq<Step<RenderChannels>>(),
                Listed { Channels: var ids } => [Step.Set<RenderChannels, Seq<Guid>>(static channels => toSeq(channels.CustomList), static (channels, listed) => channels.CustomList = [.. listed], ids)],
            },
            Step.Set<RenderChannels, RenderChannels.Modes>(static channels => channels.Mode, static (channels, mode) => channels.Mode = mode, request.Mode),
        ]));

    public static IO<Unit> Include(RenderSettingsSource source, params Seq<RenderChannel> channels)
        => from request in Read(source)
           from written in unless(channels.ForAll(request.Fills), Write(source, new Listed((request.Requested + channels.Map(static channel => channel.Id)).Distinct()))).As()
           select unit;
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
