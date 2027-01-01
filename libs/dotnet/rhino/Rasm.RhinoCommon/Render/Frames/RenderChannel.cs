using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union ChannelSource(RenderWindow, PostEffectChannel, RenderWindow.Channel) {
    internal static unsafe rhino_status Transfer(ChannelSource owner, Guid id, rhino_pixels* pixels, bool write) {
        rhino_channel_source source = owner switch {
            RenderWindow window => new() { kind = rhino_channel_source_kind.window, session = window.SessionId, channel = id },
            PostEffectChannel effect => new() { kind = rhino_channel_source_kind.effect, source = (void*)effect.CppPointer },
            RenderWindow.Channel opened => new() { kind = rhino_channel_source_kind.channel, source = (void*)opened.ConstPointer() },
        };
        return write ? NativeMethods.rhino_channel_write(&source, pixels) : NativeMethods.rhino_channel_read(&source, pixels);
    }
}

public closed record RenderChannel {
    public sealed record Standard(RenderWindow.StandardChannels Channel) : RenderChannel;
    public sealed record Custom(Guid ChannelId, string Name, int PixelSize) : RenderChannel;

    public static Standard Rgba { get; } = new(RenderWindow.StandardChannels.RGBA);
    public static Seq<Standard> Standards { get; } = toSeq(Enum.GetValues<RenderWindow.StandardChannels>())
        .Filter(static channel => channel is not RenderWindow.StandardChannels.None).Map(static channel => new Standard(channel)).Strict();

    internal Seq<Guid> ComponentIds => this is Custom ? [Id] : Components.Map(RenderWindow.ChannelId);
    internal Seq<Guid> Ids => Components.Count > 1 ? Id.Cons(ComponentIds) : ComponentIds;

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

    public bool Wireframe => this is Standard standard && IsWireframe(standard.Channel);

    private static bool IsWireframe(RenderWindow.StandardChannels channel)
        => channel is RenderWindow.StandardChannels.WireframePointsRGBA or RenderWindow.StandardChannels.WireframeIsocurvesRGBA
            or RenderWindow.StandardChannels.WireframeCurvesRGBA or RenderWindow.StandardChannels.WireframeAnnotationsRGBA;

    public int PixelBytes
        => this switch {
            Standard standard => standard.Components.Count * sizeof(float),
            Custom { PixelSize: var size } => size,
        };

    internal bool CoveredBy(HashSet<Guid> ids) => ids.Contains(Id) || (ComponentIds is { IsEmpty: false } parts && parts.ForAll(ids.Contains));

    // --- [SAMPLES]

    public static Fin<Memory2D<float>> Exact(RenderWindow.Channel channel, Rectangle region)
        => Stored(channel, region).Bind(samples => IsWireframe(RenderWindow.StandardChannelForGuid(channel.Id))
            ? Interleaved(region.Width, [samples], wireframe: true)
            : samples);

    internal static unsafe Fin<Memory2D<float>> Stored(RenderWindow.Channel channel, Rectangle region)
        => from inside in RenderRegion.Within(new Size(channel.Width, channel.Height), region)
           let bytes = channel.PixelSize()
           from order in bytes switch {
               sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
               3 * sizeof(float) => ComponentOrders.RGB,
               4 * sizeof(float) => ComponentOrders.RGBA,
               var size => Fault.Of(RhinoReason.Unsupported, (channel.Id, size)),
           }
           from read in Native.Available
               ? Block<float>(channel, region, bytes, block => ChannelSource.Transfer(channel, channel.Id, block, write: false), channel)
               : Bounded<float>(region, bytes, channel.Id).Bind(bounds => Try.lift(() => Samples(channel, region, bounds, order)).Run())
           select read;

    public static unsafe Fin<Unit> Written(RenderWindow.Channel channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => from inside in RenderRegion.Within(new Size(channel.Width, channel.Height), region)
           let bytes = channel.PixelSize()
           let wireframe = bytes == sizeof(float) && IsWireframe(RenderWindow.StandardChannelForGuid(channel.Id))
           from bounds in Bounded<float>(region, wireframe ? 4 * sizeof(float) : bytes, channel.Id)
           from lanes in Fault.Unless(pixels.Height == region.Height && pixels.Width == bounds.Width,
               RhinoReason.Mismatched, (channel.Id, region, pixels.Width, pixels.Height))
           let data = wireframe ? Packed(pixels) : pixels
           from written in Native.Available ? Native.Value<Unit>(channel, _ => Filled(data.Span, region, bytes, block => ChannelSource.Transfer(channel, channel.Id, block, write: true)), channel) : bytes switch {
               sizeof(float) => Try.lift(() => SetScalar(channel, region, data)).Run(),
               4 * sizeof(float) => Try.lift(() => SetRgba(channel, region, data.Span)).Run(),
               _ => Fault.Of(RhinoReason.Unsupported, (channel.Id, bytes)),
           }
           select unit;

    internal static Fin<Memory2D<float>> Blank(Rectangle region)
        => Bounded<float>(region, 4 * sizeof(float), Rgba)
            .Map(bounds => new Memory2D<float>(GC.AllocateUninitializedArray<float>(bounds.Length), region.Height, bounds.Width));

    internal static Fin<Memory2D<float>> Interleaved(int width, Seq<Memory2D<float>> planes, bool wireframe = false)
        => from first in planes.Head.ToFin(Fault.Of(RhinoReason.Missing, planes.Count))
           from valid in Fault.Unless(width > 0 && first.Height > 0 && (long)width * first.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, first.Height))
           from aligned in Fault.Unless(first.Width > 0 && first.Width % width is 0 && planes.Tail.ForAll(plane => (plane.Height, plane.Width) == (first.Height, width) && first.Width == width),
               RhinoReason.Invalid, planes.Map(static plane => (plane.Height, plane.Width)))
           let lanes = planes.Count is 1 ? first.Width / width : planes.Count
           from pixels in lanes switch {
               4 when planes.Count is 1 => Fin.Succ(first),
               1 or 3 or 4 => Laid(planes, width, first.Height, lanes, wireframe),
               _ => Fault.Of(RhinoReason.Unsupported, lanes),
           }
           select pixels;

    private static Memory2D<float> Laid(Seq<Memory2D<float>> planes, int width, int height, int lanes, bool wireframe) {
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * height), height, 4 * width);
        _ = Parallel.For(0, height, row => {
            if (planes is [var whole]) Widen(whole.Span.GetRowSpan(row), pixels.Span.GetRowSpan(row), wireframe);
            else {
                Span2D<float> target = pixels.Span.GetRowSpan(row).AsSpan2D(width, 4);
                target.GetColumn(3).Fill(1f);
                for (int lane = 0; lane < lanes; lane++) planes[lane].Span.GetRowSpan(row).CopyTo(target.GetColumn(lane));
            }
        });
        return pixels;
    }

    internal static void Widen(ReadOnlySpan<float> samples, Span<float> pixels, bool wireframe) {
        if (wireframe) {
            ReadOnlySpan<byte> bytes = MemoryMarshal.AsBytes(samples);
            for (int i = 0; i < pixels.Length; i++) pixels[i] = bytes[i] / (float)byte.MaxValue;
            return;
        }

        int width = pixels.Length / 4;
        ReadOnlySpan2D<float> source = samples.AsSpan2D(width, samples.Length / width);
        Span2D<float> target = pixels.AsSpan2D(width, 4);
        target.GetColumn(3).Fill(1f);
        for (int lane = 0; lane < int.Max(3, source.Width); lane++) source.GetColumn(int.Min(lane, source.Width - 1)).CopyTo(target.GetColumn(lane));
    }

    private static ReadOnlyMemory2D<float> Packed(ReadOnlyMemory2D<float> pixels) {
        Memory2D<float> packed = new(GC.AllocateUninitializedArray<float>(checked(pixels.Width / 4 * pixels.Height)), pixels.Height, pixels.Width / 4);
        _ = Parallel.For(0, pixels.Height, row => {
            ReadOnlySpan<float> source = pixels.Span.GetRowSpan(row);
            Span<byte> bytes = MemoryMarshal.AsBytes(packed.Span.GetRowSpan(row));
            for (int i = 0; i < bytes.Length; i++) bytes[i] = byte.CreateSaturating(float.Round(source[i] * byte.MaxValue, MidpointRounding.ToEven));
        });
        return packed;
    }

    // --- [PIXELS]

    internal unsafe Fin<Memory2D<T>> Read<T>(ChannelSource source, Rectangle region) where T : unmanaged
        => Block<T>(this, region, PixelBytes, pixels => ChannelSource.Transfer(source, Id, pixels, write: false), source);

    internal unsafe Fin<Unit> CopyTo(ChannelSource source, Rectangle region, Span2D<float> target)
        => Filled<float>(target, region, PixelBytes, block => ChannelSource.Transfer(source, Id, block, write: false)).ToFin(this, unit);

    internal unsafe Fin<Unit> Write<T>(ChannelSource source, Rectangle region, ReadOnlyMemory2D<T> pixels) where T : unmanaged
        => Bounded<T>(region, PixelBytes, this).Bind(_ => Native.Value<Unit>(this,
            _ => Filled(pixels.Span, region, PixelBytes, block => ChannelSource.Transfer(source, Id, block, write: true)), source));

    internal static Fin<Memory2D<byte>> Blank(Custom channel, Rectangle region)
        => Bounded<byte>(region, channel.PixelSize, channel)
            .Map(bounds => new Memory2D<byte>(new byte[bounds.Length], region.Height, bounds.Width));

    internal static Fin<Memory2D<T>> Block<T>(object subject, Rectangle region, int pixelBytes, SentEntry<rhino_pixels, rhino_status> fill, object held) where T : unmanaged
        => from bounds in Bounded<T>(region, pixelBytes, subject)
           let data = GC.AllocateUninitializedArray<T>(bounds.Length)
           from filled in Native.Value<Unit>(subject, _ => Filled(data.AsSpan2D(region.Height, bounds.Width), region, pixelBytes, fill), held)
           select new Memory2D<T>(data, region.Height, bounds.Width);

    // --- [TRANSFER]

    private static Fin<(int Width, int Length)> Bounded<T>(Rectangle region, int pixelBytes, object subject) where T : unmanaged {
        long stride = (long)region.Width * pixelBytes;
        long width = stride / sizeof(T);
        return from valid in Fault.Unless(pixelBytes > 0 && Viewports.Fits(region, new Size(int.MaxValue, int.MaxValue))
                   && stride <= int.MaxValue && width <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (subject, region, pixelBytes))
               from aligned in Fault.Unless(pixelBytes % sizeof(T) is 0, RhinoReason.Mismatched, (subject, pixelBytes, sizeof(T)))
               select ((int)width, (int)(width * region.Height));
    }

    private static Memory2D<float> Samples(RenderWindow.Channel channel, Rectangle region, (int Width, int Length) bounds, ComponentOrders order) {
        float[] samples = new float[bounds.Length];
        channel.GetValues(region, bounds.Width * sizeof(float), order, ref samples);
        return new Memory2D<float>(samples, region.Height, bounds.Width);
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

    private static nuint Pitch<T>(ReadOnlySpan2D<T> data) where T : unmanaged
        => data.Height is 1 ? (nuint)data.Width * (nuint)sizeof(T) : (nuint)Unsafe.ByteOffset(ref data.DangerousGetReference(), ref data.DangerousGetReferenceAt(1, 0));

    private static unsafe rhino_status Filled<T>(ReadOnlySpan2D<T> data, Rectangle region, int pixelBytes, SentEntry<rhino_pixels, rhino_status> fill) where T : unmanaged {
        if (data.Height != region.Height || (long)data.Width * sizeof(T) != (long)region.Width * pixelBytes) return rhino_status.mismatched;
        nuint pitch = Pitch(data);
        fixed (T* first = data) {
            rhino_pixels pixels = new() {
                data = first,
                length = checked(pitch * (nuint)(data.Height - 1) + (nuint)data.Width * (nuint)sizeof(T)),
                stride = pitch,
                region = region,
                pixel_size = (uint)pixelBytes,
            };
            return fill(&pixels);
        }
    }
}

public sealed record ChannelRequest(Option<Seq<Guid>> Listed = default) {
    public Seq<Guid> Requested
        => Listed.IfNone(static () => Seq(RenderWindow.StandardChannels.RGBA, RenderWindow.StandardChannels.DistanceFromCamera, RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds)
            .Map(RenderWindow.ChannelId));

    private Seq<RenderChannel.Standard> Standards => Requested.Map(static id => new RenderChannel.Standard(RenderWindow.StandardChannelForGuid(id)));

    internal int PixelBytes => RenderChannel.Rgba.Cons(Standards).Bind(static channel => channel.Components)
        .Distinct().Sum(static channel => new RenderChannel.Standard(channel).PixelBytes);

    private HashSet<Guid> Coverage => toHashSet(Requested + Standards.Bind(static standard => standard.ComponentIds));

    private Seq<Step<RenderChannels>> Steps
        => Listed.Match(
            Some: static ids => {
                HashSet<Guid> wanted = toHashSet(ids);
                return Seq(Mode(RenderChannels.Modes.Custom), Step.Of<RenderChannels>(held => {
                    held.CustomList = [.. ids];
                    return Matches(held);
                }) with { Holds = Matches });

                bool Matches(RenderChannels held) => toHashSet(held.CustomList) == wanted;
            },
            None: static () => Seq(Mode(RenderChannels.Modes.Automatic)));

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
        return Conversions.Present(!channels.ForAll(channel => channel.CoveredBy(available)), new ChannelRequest(Some((Requested + channels.Map(static channel => channel.Id)).Distinct())));
    }

    private static ChannelRequest Decoded(RenderChannels channels)
        => new(channels.Mode switch {
            RenderChannels.Modes.Custom => Some(toSeq(channels.CustomList)),
            RenderChannels.Modes.Automatic => None,
        });

    private static Step<RenderChannels> Mode(RenderChannels.Modes mode) => Step.Set(static (RenderChannels held) => held.Mode, mode);
}

public sealed record FrameChannels(Seq<Guid> Requested, HashSet<Guid> Available, Option<Guid> Shown) {
    public static FrameChannels Of(Seq<Guid> channels, Option<Guid> shown = default) => new(channels, toHashSet(channels), shown);
    public bool Holds(RenderChannel channel) => Available.Contains(channel.Id);
}

public sealed record RenderOwnerId(RenderWindow.StandardChannels Channel, ushort Id, Seq<Guid> Owners) {
    public static Option<ushort> Decoded(float id) => id is >= 0f and <= ushort.MaxValue && float.IsInteger(id) ? Some((ushort)id) : None;

    public static IO<Seq<RenderOwnerId>> Of(Option<Seq<RenderOwnerId>> held, Option<RhinoDoc> document, Seq<RenderWindow.StandardChannels> channels)
        => held.Match(
            Some: rows => IO.pure(rows.Filter(row => channels.Exists(channel => channel == row.Channel)).Strict()),
            None: () => document.Filter(_ => channels.Exists(static channel => channel is RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.MaterialIds)).Match(
                Some: doc => IO.lift(() => {
                    Seq<RhinoObject> objects = SceneMember.Placed(doc);
                    return channels.Bind(channel => toSeq(Numbered(doc, objects, channel).GroupBy(static row => row.Id, static row => row.Owner)
                        .Select(rows => new RenderOwnerId(channel, rows.Key, toSeq(rows).Strict())))).Strict();
                }).OnMainThread,
                None: static () => IO.pure(Seq<RenderOwnerId>())));

    public static HashMap<Guid, ushort> Unique(Seq<RenderOwnerId> rows) => toHashMap(rows.Filter(static row => row.Owners.Count is 1).Map(static row => (row.Owners[0], row.Id)));
    public static ushort Channeled(RhinoDoc doc, Guid owner) => Optional(doc.RenderMaterials.Find(owner)).Map(Channeled).IfNone(() => Channeled(owner));

    private static Seq<(ushort Id, Guid Owner)> Numbered(RhinoDoc doc, Seq<RhinoObject> objects, RenderWindow.StandardChannels channel)
        => channel switch {
            RenderWindow.StandardChannels.MaterialIds => toSeq((Conversions.Rows(doc.RenderMaterials)
                + Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Choose(static layer => Optional(layer.RenderMaterial))
                + SceneMember.Of(objects).Bind(static row => Contents.Materials(row.Item))).DistinctBy(static material => material.Id))
                .Map(static material => (Channeled(material), material.Id)),
            RenderWindow.StandardChannels.ObjectIds => objects.Map(static found => (Channeled(found.Id), found.Id)),
            _ => [],
        };

    private static ushort Channeled(RenderMaterial material) => (ushort)(material.RenderHashExclude(CrcRenderHashFlags.ExcludeLinearWorkflow, "") & short.MaxValue);
    private static ushort Channeled(Guid found) => (ushort)(RhinoMath.CRC32(0u, found.ToByteArray()) & short.MaxValue);
}
