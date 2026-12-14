using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Render.Effects;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Render.Sessions;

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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RenderWindowScope {

    // --- [WINDOWS]

    private readonly Either<RenderWindow, Atom<Option<RenderWindow>>> _window;

    private RenderWindowScope(Either<RenderWindow, Atom<Option<RenderWindow>>> window) => _window = window;

    public static RenderWindowScope Borrow(RenderWindow window) {
        ArgumentNullException.ThrowIfNull(window);
        return new(window);
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<T> WithDocumentWindow<T>(RhinoDoc document, ViewInfo camera, Size extent, Func<RenderWindowScope, IO<T>> useWindow)
        => (from opened in Products.Acquired(
                Native.Call<nint>((document, extent), (_, window) => {
                    rasm_rhino_status status = NativeMethods.rasm_rhino_render_window_create(document.RuntimeSerialNumber, (void*)ConstPointer(camera), extent.Width, extent.Height, (void**)window);
                    GC.KeepAlive(camera);
                    return status;
                }).Map(static address => Atom(Optional(WrapWindow(address)))),
                static cell => IO.lift(() => Destroyed(cell)).OnUiThread())
            from result in useWindow(new RenderWindowScope(opened))
            select result).Bracket();

    [SupportedOSPlatform("macos")]
    private static unsafe Unit Destroyed(Atom<Option<RenderWindow>> cell)
        => cell.Value.Iter(window => {
            cell.Swap(static _ => None);
            NativeMethods.rasm_rhino_render_window_destroy((void*)ConstPointer(window));
        });

    // --- [CHANNELS]

    public IO<WindowChannels> ChannelState()
        => Use<WindowChannels>(static window => {
            Seq<RenderWindow.StandardChannels> Held(Func<Guid, bool> holds) => Channels.Standard.Filter(row => holds(row.Id)).Map(static row => row.Channel);
            return new WindowChannels(Requested(window), toHashSet(Held(window.IsChannelAvailable)), Held(window.IsChannelShown).Head);
        });

    public IO<Seq<RenderWindow.StandardChannels>> AddRequested()
        => Use(static window => Products.Each(
            Requested(window).Filter(channel => !window.IsChannelAvailable(RenderWindow.ChannelId(channel))),
            (channel, index) => Fault.Unless(window.AddChannel(channel), RhinoReason.Declined, channel, index).Map(_ => channel)));

    internal IO<Unit> AddRequested(Seq<RenderChannel> channels, Option<RenderChannel> initial)
        => from standard in AddRequested()
           from requested in Use(static window => Fin.Succ(toSet(window.GetRequestedRenderChannels())))
           let custom = channels.Choose(static channel => Optional(channel as RenderChannel.Custom))
               .Filter(channel => requested.Contains(channel.Id) || initial.Exists(output => output.Id == channel.Id)).Strict()
           from added in OperatingSystem.IsMacOSVersionAtLeast(27)
               ? custom.TraverseM(Add).As().Map(unit)
               : IO.lift(() => Fault.Unless(custom.IsEmpty, RhinoReason.Unsupported, custom))
           select added;

    public IO<Unit> Add(RenderWindow.StandardChannels channel)
        => Use(window => Fault.Unless(window.IsChannelAvailable(RenderWindow.ChannelId(channel)) || window.AddChannel(channel), RhinoReason.Declined, channel));

    [SupportedOSPlatform("macos")]
    public unsafe IO<Unit> Add(RenderChannel.Custom channel)
        => Use(window =>
            Fault.Unless(channel.PixelSize > 0, RhinoReason.OutOfRange, channel).Bind(_ => Native.Invoke<Unit>(channel, (_, _) => NativeMethods.rasm_rhino_render_window_channel_add((void*)ConstPointer(window), channel.Id, (uint)channel.PixelSize)))).OnUiThread();

    private static Seq<RenderWindow.StandardChannels> Requested(RenderWindow window)
        => toSeq(window.GetRequestedRenderChannelsAsStandardChannels()).Filter(static channel => channel is not RenderWindow.StandardChannels.None).Strict();

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel)
        => Use(window =>
            (channel is RenderWindow.StandardChannels.RGBA ? Seq(channel) : Channels.Components(channel)).TraverseM(part => ReadStandard(window, part)).As().Bind(Channels.Widened));

    [SupportedOSPlatform("macos")]
    public unsafe IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Rectangle region)
        => Use(window => Channels.ReadBlock<byte>(channel, region, channel.PixelSize,
            (buffer, pixels) => NativeMethods.rasm_rhino_render_window_channel_read((void*)ConstPointer(window), channel.Id, buffer, pixels)));

    [SupportedOSPlatform("macos")]
    public unsafe IO<Unit> Write(RenderChannel channel, Rectangle region, ReadOnlyMemory<byte> pixels, int stride)
        => Use(window =>
            Fault.Unless(channel.PixelBytes > 0 && stride > 0, RhinoReason.OutOfRange, (channel, stride)).Bind(_ => Native.Invoke<Unit>(channel, (_, _) => {
                rasm_rhino_pixel_buffer buffer = Channels.Buffer(region, channel.PixelBytes, stride, pixels.Length);
                fixed (byte* first = pixels.Span)
                    return NativeMethods.rasm_rhino_render_window_channel_write((void*)ConstPointer(window), channel.Id, &buffer, first);
            })));

    // --- [FILES]

    [SupportedOSPlatform("macos")]
    public unsafe IO<Unit> Save(OutputPath destination, bool saveAlpha, Option<Guid> renderer = default)
        => Use(window => {
            string path = destination;
            return from valid in Fault.Unless(!path.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, destination)
                   from saved in Native.Invoke<rasm_rhino_render_file_result>(destination, (_, result) => {
                       using StringWrapper name = new(path);
                       return NativeMethods.rasm_rhino_render_window_save((void*)ConstPointer(window), (void*)name.ConstPointer, renderer.IfNone(Guid.Empty), saveAlpha, result);
                   })
                   from accepted in saved switch {
                       rasm_rhino_render_file_result.success => Fin.Succ(unit),
                       rasm_rhino_render_file_result.wrong_renderer => Fault.Of(RhinoReason.Mismatched, (destination, renderer, saved)),
                       rasm_rhino_render_file_result.open_read_fail or rasm_rhino_render_file_result.read_fail or rasm_rhino_render_file_result.read_exception =>
                           Fault.Of(RhinoReason.Unreadable, (destination, saved)),
                       rasm_rhino_render_file_result.open_write_fail or rasm_rhino_render_file_result.write_fail or rasm_rhino_render_file_result.write_exception =>
                           Fault.Of(RhinoReason.Unwritable, (destination, saved)),
                   }
                   select accepted;
        }).OnUiThread();

    // --- [EFFECTS]

    [SupportedOSPlatform("macos")]
    public unsafe IO<Memory2D<byte>> RunEffects(PostEffectRun request)
        => Use(window => Channels.ReadBlock<byte>(request, request.Region, request.Output.PixelBytes, (buffer, pixels) => {
            rasm_rhino_effect_run run = new() {
                showing_channel = request.ShowingChannel,
                output_channel = request.Output.Id,
                stages = (rasm_rhino_render_stage)request.Stages,
                context = (rasm_rhino_effect_context)request.Context,
                histograms = (rasm_rhino_effect_histogram)request.Histograms,
                rendering = request.Rendering,
            };
            return NativeMethods.rasm_rhino_render_effects_run((void*)ConstPointer(window), &run, buffer, pixels);
        })).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> Overlays(RhinoDoc document, ViewInfo camera, Guid displayMode, Size extent, OverlayFeatures features, OverlayFormat format = OverlayFormat.Rgba)
        => IO.lift(() => Channels.ReadBlock<byte>(features, new Rectangle(default, extent), format switch {
            OverlayFormat.Rgba => 4,
            OverlayFormat.Coverage => 1,
        }, (buffer, pixels) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_render_overlays_read(document.RuntimeSerialNumber, (void*)ConstPointer(camera), displayMode,
                (rasm_rhino_overlay_feature)features, (rasm_rhino_overlay_format)format, buffer, pixels);
            GC.KeepAlive(camera);
            return status;
        })).OnUiThread();

    // --- [INTEROP]

    private IO<T> Use<T>(Func<RenderWindow, Fin<T>> operate)
        => _window.Match(
            Left: borrowed => IO.lift(() => Operated(Some(borrowed), operate)),
            Right: owned => IO.lift(() => Operated(owned.Value, operate)).OnUiThread());

    private static Fin<T> Operated<T>(Option<RenderWindow> found, Func<RenderWindow, Fin<T>> operate)
        => found.Filter(static window => ConstPointer(window) != nint.Zero).Match(
            Some: window => {
                Fin<T> answer = operate(window);
                GC.KeepAlive(window);
                return answer;
            },
            None: static () => Fault.Of(RhinoReason.Unavailable, typeof(RenderWindowScope)));

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern RenderWindow WrapWindow(nint window);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(RenderWindow window);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(ViewInfo view);

    private static Fin<(Memory2D<float> Native, int Width)> ReadStandard(RenderWindow window, RenderWindow.StandardChannels channel) {
        using RenderWindow.Channel? opened = window.OpenChannel(channel);
        return from held in Conversions.Required(opened, subject: channel)
               from native in Channels.Read(held, new Rectangle(0, 0, held.Width, held.Height))
               select (native, held.Width);
    }
}
