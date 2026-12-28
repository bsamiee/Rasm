using System.ComponentModel;
using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderedFrame {
    public IO<Size> Size { get; }
    public IO<FrameChannels> Channels { get; }
    public IRenderedFrame Source => this;
    public Option<CameraView> View => None;
    [Description("What the numbers in its object and material channels stand for, once the picture is captured or saved with them")]
    public Option<Seq<RenderOwnerId>> Owners => None;
    [Description("Four samples a pixel, row after row from the top. A lone value fills all three colors, and what holds no alpha is opaque")]
    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default);

    [Description("One picture of frames that each hold a tile of it")]
    public static Fin<IRenderedFrame> Joined(Size picture, Seq<(PictureTile Tile, IRenderedFrame Frame)> tiles)
        => Fault.Unless(tiles.ForAll(row => row.Tile.Drawn.Contains(row.Tile.Area) && Viewports.Fits(row.Tile.Drawn, picture))
                && tiles.Sum(static row => (long)row.Tile.Area.Width * row.Tile.Area.Height) == (long)picture.Width * picture.Height,
                RhinoReason.Mismatched, (picture, tiles.Map(static row => row.Tile)))
            .Map<IRenderedFrame>(_ => new TiledFrame(picture, tiles.Strict()));
}

file sealed class TiledFrame(Size picture, Seq<(PictureTile Tile, IRenderedFrame Frame)> tiles) : IRenderedFrame {
    public IO<Size> Size => IO.pure(picture);

    public IO<FrameChannels> Channels
        => tiles.MapM(static row => row.Frame.Channels).Map(static held => held[0] with {
            Requested = held[0].Requested.Filter(id => held.ForAll(row => row.Requested.Exists(other => other == id))),
            Available = held[0].Available.Filter(id => held.ForAll(row => row.Available.Contains(id))),
        });

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => from area in IO.lift(RenderRegion.Within(picture, region))
           from pixels in IO.lift(RenderChannel.Blank(area))
           from copied in tiles.Filter(row => row.Tile.Area.IntersectsWith(area)).IterM(row => Copied(row.Tile, row.Frame, channel, area, pixels))
           select pixels;

    private static IO<Unit> Copied(PictureTile tile, IRenderedFrame frame, RenderWindow.StandardChannels channel, Rectangle area, Memory2D<float> pixels) {
        Rectangle shared = Rectangle.Intersect(tile.Area, area);
        return frame.Read(channel, Some(shared with { X = shared.X - tile.Drawn.X, Y = shared.Y - tile.Drawn.Y })).Bind(read =>
            IO.lift(() => Fault.Unless(read.Span.TryCopyTo(pixels.Slice(shared.Y - area.Y, 4 * (shared.X - area.X), shared.Height, 4 * shared.Width).Span),
                RhinoReason.Mismatched, (tile, channel, read.Width, read.Height))));
    }
}

[Description("Files of the frames of a shot by number, each with every size it was saved at. Effects that read other frames than the one they draw take them from here")]
public sealed record FrameSequence([property: Description("Frames a second")] double Rate, HashMap<int, Seq<FilePath>> Files) {
    [Description("How many frames the shot has, counted from 0. An effect that reads one of them without a file then fails by its number. Unset, it takes that frame as one past the end, as for a look at a film half rendered")]
    public Option<int> Frames { get; init; }
}

[Description("A finished picture with the model and the camera it shows")]
public sealed record RenderedView(IRenderedFrame Frame, RhinoDoc Document, CameraView Camera) {
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<Rectangle> Window { get; init; }
    [Description("The state of the model it was rendered from")]
    public Option<DocumentStamp> Stamp { get; init; }

    [Description("Reads the shot the picture is a frame of")]
    public IO<Option<FrameSequence>> Shot { get; init; } = IO.pure(Option<FrameSequence>.None);

    [Description("Hears why an effect was left out where the picture is graded without it, in place of the log")]
    public Option<Func<Error, IO<Unit>>> Noted { get; init; }

    internal static IO<RenderedView> Of(RhinoDoc doc, RenderJob job, RenderSession session)
        => from camera in session.Camera
           from previous in IO.lift(job.PreviousCamera.Traverse(view => session.Reframe(view, camera)).As())
           select new RenderedView(session.Frame, doc, camera) { Time = job.Time, PreviousCamera = previous, Window = Some(session.DataWindow) };
}

[Description("A window of Rhino's renderer, filled by whoever renders into it")]
public sealed class RenderFrame : IRenderedFrame {
    private readonly IO<Option<RenderWindow>> _window;
    private readonly Option<(RhinoDoc Document, CameraView Camera)> _owner;

    private RenderFrame(IO<Option<RenderWindow>> window, Option<(RhinoDoc Document, CameraView Camera)> owner) => (_window, _owner) = (window, owner);

    public static RenderFrame Of(RenderWindow window) => new(IO.pure(Some(window)), None);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<RenderFrame> Create(RhinoDoc doc, CameraView camera)
        => Scopes.Acquired(
            (from view in use(IO.lift(camera.Info))
             from window in IO.lift(() => Native.Value<Guid>(doc, session => Created(doc, view, camera.Pixels, session), view))
                 .Transferring(session => IO.lift(() => Conversions.Required(RenderWindow.FromSessionId(session), subject: session)), Destroy)
             select Ref(Some(window))).Bracket().OnMainThread,
            static cell => cell.Exchange(static _ => None).Bind(prior => prior.Traverse(static window => Destroy(window.SessionId)).As().Map(unit)).OnMainThread)
            .Map(cell => new RenderFrame(IO.lift(() => cell.Value), Some((doc, camera))));

    // --- [WINDOW]

    public IO<Size> Size => Use(static window => Fin.Succ(window.Size()));

    public Option<CameraView> View => _owner.Map(static held => held.Camera);

    internal IO<HashSet<Guid>> RequestedChannels => Use(static window => Fin.Succ(toHashSet(window.GetRequestedRenderChannels())));

    public IO<FrameChannels> Channels
        => Use(static window =>
            from requested in Fin.Succ(toSeq(window.GetRequestedRenderChannels()).Strict())
            let known = (RenderChannel.Standards.Map(static channel => channel.Id) + requested).Distinct().Strict()
            from shown in Showing(window, known)
            select new FrameChannels(requested, toHashSet((known + shown.ToSeq()).Filter(window.IsChannelAvailable)), shown));

    private static unsafe Fin<Option<Guid>> Showing(RenderWindow window, Seq<Guid> known)
        => Native.Available && window.SessionId != Guid.Empty
            ? Native.Value<rhino_render_window>(window.SessionId, read => RenderNative.rhino_render_window_read(window.SessionId, read), window)
                .Map(static read => Conversions.Present(read.shown_channel))
            : known.Find(window.IsChannelShown);

    public IO<Unit> Rendering(bool on) => Use(window => Try.lift(() => window.SetIsRendering(on)).Run());

    public IO<Unit> Progress(string text, float fraction)
        => Use(window => Fault.Unless(fraction is >= 0f and <= 1f, RhinoReason.OutOfRange, fraction)
            .Bind(_ => Try.lift(() => window.SetProgress(text, fraction)).Run()));

    public IO<Unit> Invalidate(Option<Rectangle> region = default)
        => Use(window => region.Match(
            Some: area => RenderRegion.Within(window.Size(), area).Bind(block => Try.lift(() => window.InvalidateArea(block)).Run()),
            None: () => Try.lift(window.Invalidate).Run()));

    public IO<Unit> Output(Rectangle region)
        => Use(window => RenderRegion.Within(window.Size(), region).Bind(area => Try.lift(() => window.SetRenderOutputRect(area)).Run()));

    // --- [CHANNELS]

    public IO<Unit> Add(params Seq<RenderChannel> channels)
        => Use(window =>
            from missing in Fin.Succ(channels.Filter(channel => !window.IsChannelAvailable(channel.Id)).Distinct().Strict())
            let wireframeOwner = _owner.Filter(_ => missing.Exists(static channel => channel.Wireframe))
            from wires in wireframeOwner.Traverse(held => AddWireframe(window, held.Document, held.Camera)).As()
            from added in Calls.Each(missing.Filter(channel => wireframeOwner.IsNone || !channel.Wireframe), (channel, index) => Added(window, channel, index))
            select unit).OnMainThread;

    public IO<Unit> Show(RenderChannel channel)
        => Use(window => Set(window, channel, new() { id = channel.Id, shows = true })).OnMainThread;

    public IO<(float Least, float Most)> Range(RenderWindow.StandardChannels channel) => Use(window => Opened(window, channel, static opened => Fin.Succ(Ends(opened))));

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use(window => from area in RenderRegion.Within(window.Size(), region)
                         from pixels in RenderChannel.Blank(area)
                         from read in Filled(window, new(channel), area, pixels.Span)
                         select pixels);

    [Description("Reads a channel into memory the caller makes, handed what fills it: four samples a pixel, or as many as the channel holds")]
    public IO<T> Read<T>(RenderWindow.StandardChannels channel, Rectangle region, Func<Action<Span<float>>, T> build)
        => Use(window => RenderRegion.Within(window.Size(), region).Bind(area => Try.lift(() => build(pixels =>
            ignore(Filled(window, new(channel), area, pixels.AsSpan2D(area.Height, pixels.Length / area.Height)).ThrowIfFail()))).Run()));

    private static Fin<Unit> Filled(RenderWindow window, RenderChannel.Standard channel, Rectangle region, Span2D<float> pixels) {
        int lanes = channel.PixelBytes / sizeof(float);
        bool direct = pixels.Width == region.Width * lanes;
        using MemoryOwner<float> packed = MemoryOwner<float>.Allocate(direct ? 0 : checked(region.Width * region.Height * lanes));
        Span2D<float> samples = direct ? pixels : packed.Span.AsSpan2D(region.Height, region.Width * lanes);
        Fin<Unit> read = Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Exact(channel, ChannelSource(window, channel.Id), region, samples)
            : Copied(Opened(window, channel.Channel, opened => RenderChannel.Exact(opened, region)), samples);
        for (int row = 0; read.IsSucc && !direct && row < region.Height; row++)
            RenderChannel.Widen(samples.GetRowSpan(row).AsSpan2D(region.Width, lanes), pixels.GetRowSpan(row).AsSpan2D(region.Width, 4));
        return read;
    }

    private static Fin<Unit> Copied(Fin<Memory2D<float>> read, Span2D<float> target)
        => read switch {
            Fin<Memory2D<float>>.Succ(var samples) when samples.Span.TryCopyTo(target) => unit,
            Fin<Memory2D<float>>.Succ(var samples) => Fault.Of(RhinoReason.Mismatched, (samples.Width, samples.Height, target.Width, target.Height)),
            _ => read.Map(static _ => unit),
        };

    public IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Option<Rectangle> region = default)
        => Use(window => RenderChannel.Pixels(channel, ChannelSource(window, channel.Id), region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    public IO<Unit> Write(RenderWindow.StandardChannels channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => Use(window => Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Pixels(new RenderChannel.Standard(channel), ChannelSource(window, RenderWindow.ChannelId(channel)), region, pixels)
            : Opened(window, channel, opened => RenderChannel.Written(opened, region, pixels)));

    public IO<Unit> Write(RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Use(window => RenderChannel.Pixels(channel, ChannelSource(window, channel.Id), region, pixels));

    [Description("One channel of a region after the post effects of these stages, every stage unless stated, have run over the window")]
    public unsafe IO<Memory2D<byte>> Run(Rectangle region, Guid showing, RenderChannel output, Option<Seq<PostEffectType>> stages = default, bool gamma = true,
        PostEffectExecuteContexts context = PostEffectExecuteContexts.ProductionRendering, PostEffectHistograms histograms = default, bool rendering = false) {
        rhino_effect_run stated = new() {
            showing_channel = showing,
            output_channel = output.Id,
            stages = stages.IfNone(static () => toSeq(Enum.GetValues<PostEffectType>())).Fold(gamma ? rhino_render_stage_flags.gamma : rhino_render_stage_flags.none, static (held, stage) => held | stage switch {
                PostEffectType.Early => rhino_render_stage_flags.early,
                PostEffectType.ToneMapping => rhino_render_stage_flags.tone_mapping,
                PostEffectType.Late => rhino_render_stage_flags.late,
            }),
            context = (rhino_effect_context)context,
            histograms = (rhino_effect_histogram_flags)histograms,
            rendering = rendering,
        };
        return Use(window => RenderChannel.Block<byte>((region, output), region, output.PixelBytes, pixels => Ran(window, stated, pixels), window)).OnMainThread;
    }

    // --- [FILES]

    [Description("Writes the window as Rhino does: with its channels and effects where the extension is .rimage, else as the picture it shows")]
    public unsafe IO<Unit> Write(FilePath path, bool alpha = false, Option<Guid> renderer = default) {
        rhino_render_file file = path.Extension == Some(FrameFile.Extension)
            ? new() { frame_buffer = true } : new() { renderer = Conversions.Unset(renderer), saves_alpha = alpha };
        return Use(window => Native.Value<rhino_render_file_result>(path, result => Native.Sent(path, text => Saved(window, file with { filename = text }, result)), window)
            .Bind(Conversions.Known)
            .Bind(written => written switch {
                rhino_render_file_result.success => Fin.Succ(unit),
                rhino_render_file_result.wrong_renderer => Fault.Of(RhinoReason.Mismatched, (path, file.renderer, written)),
                rhino_render_file_result.open_read_fail or rhino_render_file_result.read_fail or rhino_render_file_result.read_exception =>
                    Fault.Of(RhinoReason.Unreadable, (path, written)),
                rhino_render_file_result.open_write_fail or rhino_render_file_result.write_fail or rhino_render_file_result.write_exception =>
                    Fault.Of(RhinoReason.Unwritable, (path, written)),
            }))
            .OnMainThread;
    }

    private static unsafe rhino_status Saved(RenderWindow window, rhino_render_file file, rhino_render_file_result* result)
        => RenderNative.rhino_render_window_save(window.SessionId, &file, result);

    // --- [INTEROP]

    private IO<T> Use<T>(Func<RenderWindow, Fin<T>> operate) {
        IO<T> read = _window.Bind(found => IO.lift(() => found
            .Bind(static held => held.SessionId == Guid.Empty ? Some(held) : Optional(RenderWindow.FromSessionId(held.SessionId)))
            .ToFin(Fault.Of(RhinoReason.Unavailable, typeof(RenderFrame)))
            .Bind(window => {
                Fin<T> result = operate(window);
                GC.KeepAlive(window);
                return result;
            })));
        return _owner.IsSome ? read.OnMainThread : read;
    }

    private static Fin<Unit> Added(RenderWindow window, RenderChannel channel, int index)
        => channel switch {
            RenderChannel.Standard { Channel: var standard } => Fault.Unless(window.AddChannel(standard), RhinoReason.Declined, channel, index),
            RenderChannel.Custom custom => Fault.Unless(custom.PixelSize > 0, RhinoReason.OutOfRange, custom, index)
                .Bind(_ => Set(window, custom, new() { id = custom.Id, pixel_size = (uint)custom.PixelSize })),
        };

    private static unsafe Fin<Unit> Set(RenderWindow window, RenderChannel channel, rhino_render_channel stated)
        => Native.Value<Unit>(channel, _ => Native.Sent<rhino_render_channel, rhino_status>(stated, row => RenderNative.rhino_render_window_channel_set(window.SessionId, row)), window);

    private static Fin<Unit> AddWireframe(RenderWindow window, RhinoDoc doc, CameraView camera)
        => camera.Projection().Bind(projection => Try.lift(() => {
            using (projection)
                return window.AddWireframeChannel(doc, projection, camera.Pixels, new Rectangle(System.Drawing.Point.Empty, camera.Pixels));
        }).Run())
            .Bind(added => Fault.Unless(added, RhinoReason.Declined, (doc.RuntimeSerialNumber, camera.Pixels)));

    private static Fin<T> Opened<T>(RenderWindow window, RenderWindow.StandardChannels channel, Func<RenderWindow.Channel, Fin<T>> read) {
        using RenderWindow.Channel? opened = window.OpenChannel(channel);
        return Conversions.Required(opened, subject: channel).Bind(read);
    }

    private static (float Least, float Most) Ends(RenderWindow.Channel channel) {
        channel.GetMinMaxValues(out float least, out float most);
        return (least, most);
    }

    private static rhino_channel_source ChannelSource(RenderWindow window, Guid channel)
        => new() { session = window.SessionId, channel = channel, kind = rhino_channel_source_kind.window };

    private static IO<Unit> Destroy(Guid session)
        => IO.lift(() => RenderSession.Command(session, rhino_render_session_command.dispose)) | @catch(static error => error.Only(RhinoReason.Missing), unitIO);

    private static unsafe rhino_status Created(RhinoDoc doc, ViewInfo view, Size pixels, Guid* session) {
        rhino_render_view held = new() {
            viewport = (ON_Viewport*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode, blur_distance = view.FocalBlurDistance, blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter, blur_samples = view.FocalBlurSampleCount,
        };
        return RenderNative.rhino_render_window_create(doc.RuntimeSerialNumber, &held, pixels.Width, pixels.Height, session);
    }

    private static unsafe rhino_status Ran(RenderWindow window, rhino_effect_run run, rhino_pixels* pixels) => RenderNative.rhino_render_effects_run(window.SessionId, &run, pixels);
}
