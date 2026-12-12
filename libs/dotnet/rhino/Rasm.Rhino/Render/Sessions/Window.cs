using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Rhino.Render.Effects;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Rhino.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum RenderStages {
    None = (int)rasm_rhino_render_stage.none,
    Early = (int)rasm_rhino_render_stage.early,
    ToneMapping = (int)rasm_rhino_render_stage.tone_mapping,
    Late = (int)rasm_rhino_render_stage.late,
    Gamma = (int)rasm_rhino_render_stage.gamma,
}

public enum EffectContext {
    Production = (int)rasm_rhino_effect_context.production,
    Realtime = (int)rasm_rhino_effect_context.realtime,
    Viewport = (int)rasm_rhino_effect_context.viewport,
    Thumbnail = (int)rasm_rhino_effect_context.thumbnail,
    Hdr = (int)rasm_rhino_effect_context.hdr,
}

[Flags]
public enum EffectHistograms {
    None = (int)rasm_rhino_effect_histogram.none,
    BeforeEarly = (int)rasm_rhino_effect_histogram.before_early,
    BeforeToneMapping = (int)rasm_rhino_effect_histogram.before_tone_mapping,
    AfterToneMapping = (int)rasm_rhino_effect_histogram.after_tone_mapping,
    AfterLate = (int)rasm_rhino_effect_histogram.after_late,
}

[Flags]
public enum OverlayFeatures {
    None = 0,
    Points = (int)rasm_rhino_overlay_feature.points,
    Lights = (int)rasm_rhino_overlay_feature.lights,
    MeshWires = (int)rasm_rhino_overlay_feature.mesh_wires,
    Isocurves = (int)rasm_rhino_overlay_feature.isocurves,
    Edges = (int)rasm_rhino_overlay_feature.edges,
    Text = (int)rasm_rhino_overlay_feature.text,
    Curves = (int)rasm_rhino_overlay_feature.curves,
    Annotations = (int)rasm_rhino_overlay_feature.annotations,
    SubDWires = (int)rasm_rhino_overlay_feature.subd_wires,
    SectionFill = (int)rasm_rhino_overlay_feature.section_fill,
    SectionBoundary = (int)rasm_rhino_overlay_feature.section_boundary,
}

public enum OverlayFormat {
    Rgba = (int)rasm_rhino_overlay_format.rgba,
    Coverage = (int)rasm_rhino_overlay_format.coverage,
}

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderChannel {
    public sealed record Standard(RenderWindow.StandardChannels Channel) : RenderChannel;
    public sealed record Custom(Guid ChannelId, string Name, int PixelSize) : RenderChannel;

    public Guid Id => Switch(standard: static value => RenderWindow.ChannelId(value.Channel), custom: static value => value.ChannelId);

    internal int PixelBytes => Switch(
        standard: static value => Channels.Components(value.Channel).Count * sizeof(float),
        custom: static value => value.PixelSize);
}

public sealed record PostEffectRun(Rectangle Region, Guid ShowingChannel, RenderChannel Output, RenderStages Stages, EffectContext Context) {
    public EffectHistograms Histograms { get; init; }
    public bool Rendering { get; init; }
}

public sealed record WindowChannels(
    Seq<RenderWindow.StandardChannels> Requested,
    HashSet<RenderWindow.StandardChannels> Available,
    Option<RenderWindow.StandardChannels> Shown);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderWindows {

    // --- [WINDOWS]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<T> WithDocumentWindow<T>(RhinoDoc document, ViewInfo camera, Size extent, Func<RenderWindow, IO<T>> useWindow) =>
        (from opened in Products.Acquired(
             Native.Call<nint>((document, extent), (_, window) => {
                 rasm_rhino_status status = NativeMethods.rasm_rhino_render_window_create(document.RuntimeSerialNumber, (void*)ConstPointer(camera), extent.Width, extent.Height, (void**)window);
                 GC.KeepAlive(camera);
                 return status;
             }),
             static window => IO.lift(() => NativeMethods.rasm_rhino_render_window_destroy((void*)window)).OnUiThread())
         from result in useWindow(WrapWindow(opened))
         select result).Bracket();

    // --- [CHANNELS]

    public static IO<WindowChannels> ChannelState(RenderWindow window) =>
        from requested in IO.lift(() => Known(window.GetRequestedRenderChannelsAsStandardChannels()))
        let members = Known(Enum.GetValues<RenderWindow.StandardChannels>())
        from available in IO.lift(() => toHashSet(members.Filter(channel => window.IsChannelAvailable(RenderWindow.ChannelId(channel)))))
        from shown in IO.lift(() => members.Find(channel => window.IsChannelShown(RenderWindow.ChannelId(channel))))
        select new WindowChannels(requested, available, shown);

    public static IO<Seq<RenderWindow.StandardChannels>> AddRequested(RenderWindow window) =>
        from channels in ChannelState(window)
        let missing = channels.Requested.Filter(channel => !channels.Available.Contains(channel)).Strict()
        from added in IO.lift(Products.Each(missing, (channel, index) => Fault.Unless(window.AddChannel(channel), RhinoReason.Declined, channel, index)))
        select missing;

    internal static IO<Unit> AddRequested(RenderWindow window, Seq<RenderChannel> channels) =>
        from standard in AddRequested(window)
        from custom in OperatingSystem.IsMacOSVersionAtLeast(27)
            ? from requested in IO.lift(() => toSet(window.GetRequestedRenderChannels()))
              from added in channels.Choose(static channel => Optional(channel as RenderChannel.Custom))
                  .Filter(channel => requested.Contains(channel.Id)).TraverseM(channel => Add(window, channel)).As()
              select unit
            : IO.pure(unit)
        select custom;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Unit> Add(RenderWindow window, RenderChannel.Custom channel) =>
        from valid in IO.lift(Fault.Unless(channel.PixelSize > 0, RhinoReason.OutOfRange, channel))
        from added in Native.Call<Unit>(channel, (_, _) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_render_window_channel_add((void*)ConstPointer(window), channel.Id, (uint)channel.PixelSize);
            GC.KeepAlive(window);
            return status;
        })
        select added;

    private static Seq<RenderWindow.StandardChannels> Known(RenderWindow.StandardChannels[] channels) =>
        toSeq(channels).Filter(static channel => channel is not RenderWindow.StandardChannels.None).Strict();

    // --- [PIXELS]

    public static IO<Memory2D<float>> Read(RenderWindow window, RenderWindow.StandardChannels channel) =>
        from parts in (channel is RenderWindow.StandardChannels.RGBA ? Seq(channel) : Channels.Components(channel)).TraverseM(part => ReadStandard(window, part)).As()
        from pixels in IO.lift(Channels.Widened(parts))
        select pixels;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> Read(RenderWindow window, RenderChannel.Custom channel, Rectangle region) =>
        IO.lift(() =>
            from output in Allocate(region, channel.PixelSize)
            from read in Native.Invoke<Unit>(channel, (_, _) => {
                rasm_rhino_pixel_buffer buffer = output.Layout;
                fixed (byte* pixels = output.Data) {
                    rasm_rhino_status status = NativeMethods.rasm_rhino_render_window_channel_read((void*)ConstPointer(window), channel.Id, &buffer, pixels);
                    GC.KeepAlive(window);
                    return status;
                }
            })
            select new Memory2D<byte>(output.Data, region.Height, (int)output.Layout.stride));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Unit> Write(RenderWindow window, RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory<byte> pixels, int stride) =>
        IO.lift(() =>
            from valid in Fault.Unless(channel.PixelSize > 0 && stride > 0, RhinoReason.OutOfRange, (channel, stride))
            from stored in Native.Invoke<Unit>(channel, (_, _) => {
                rasm_rhino_pixel_buffer buffer = Buffer(region, channel.PixelSize, stride, pixels.Length);
                fixed (byte* first = pixels.Span) {
                    rasm_rhino_status status = NativeMethods.rasm_rhino_render_window_channel_write((void*)ConstPointer(window), channel.Id, &buffer, first);
                    GC.KeepAlive(window);
                    return status;
                }
            })
            select stored);

    // --- [EFFECTS]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> RunEffects(RenderWindow window, PostEffectRun request) =>
        from output in IO.lift(() => Allocate(request.Region, request.Output.PixelBytes))
        from processed in Native.Call<Unit>(request, (_, _) => {
            rasm_rhino_effect_run run = new() {
                showing_channel = request.ShowingChannel,
                output_channel = request.Output.Id,
                stages = (rasm_rhino_render_stage)request.Stages,
                context = (rasm_rhino_effect_context)request.Context,
                histograms = (rasm_rhino_effect_histogram)request.Histograms,
                rendering = request.Rendering,
            };
            rasm_rhino_pixel_buffer buffer = output.Layout;
            fixed (byte* pixels = output.Data) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_render_effects_run((void*)ConstPointer(window), &run, &buffer, pixels);
                GC.KeepAlive(window);
                return status;
            }
        })
        select new Memory2D<byte>(output.Data, request.Region.Height, (int)output.Layout.stride);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> Overlays(RhinoDoc document, ViewInfo camera, Guid displayMode, Size extent, OverlayFeatures features, OverlayFormat format = OverlayFormat.Rgba) =>
        from output in IO.lift(() => Allocate(new Rectangle(default, extent), format switch {
            OverlayFormat.Rgba => 4,
            OverlayFormat.Coverage => 1,
        }))
        from rendered in Native.Call<Unit>(features, (_, _) => {
            rasm_rhino_pixel_buffer buffer = output.Layout;
            fixed (byte* pixels = output.Data) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_render_overlays_read(document.RuntimeSerialNumber, (void*)ConstPointer(camera), displayMode,
                    (rasm_rhino_overlay_feature)features, (rasm_rhino_overlay_format)format, &buffer, pixels);
                GC.KeepAlive(camera);
                return status;
            }
        })
        select new Memory2D<byte>(output.Data, extent.Height, (int)output.Layout.stride);

    // --- [INTEROP]

    private static Fin<(byte[] Data, rasm_rhino_pixel_buffer Layout)> Allocate(Rectangle region, int pixelBytes) =>
        from valid in Fault.Unless(region is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && pixelBytes > 0, RhinoReason.OutOfRange, (region, pixelBytes))
        let stride = (long)region.Width * pixelBytes
        from bounded in Fault.Unless(stride <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (region, pixelBytes))
        let count = (int)stride * region.Height
        select (GC.AllocateUninitializedArray<byte>(count), Buffer(region, pixelBytes, (int)stride, count));

    private static rasm_rhino_pixel_buffer Buffer(Rectangle region, int bytes, int stride, int count) => new() {
        region = new rasm_rhino_pixel_region { x = region.X, y = region.Y, width = region.Width, height = region.Height },
        pixel_size = (uint)bytes,
        stride = (nuint)stride,
        count = (nuint)count,
    };

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern RenderWindow WrapWindow(nint window);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(RenderWindow window);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(ViewInfo view);

    private static IO<(Memory2D<float> Native, int Width)> ReadStandard(RenderWindow window, RenderWindow.StandardChannels channel) =>
        (from opened in use(Products.Of(() => window.OpenChannel(channel)))
         from native in IO.lift(Channels.Read(opened, new Rectangle(0, 0, opened.Width, opened.Height)))
         select (native, opened.Width)).Bracket();
}
