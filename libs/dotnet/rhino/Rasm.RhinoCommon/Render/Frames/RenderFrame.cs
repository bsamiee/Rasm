using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderedFrame {
    public IO<Size> Size { get; }
    public IO<FrameChannels> Channels { get; }

    public IRenderedFrame Source => this;
    public Option<CameraView> View => None;
    public Option<Seq<RenderOwnerId>> Owners => None;

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default);

    public static Fin<IRenderedFrame> Joined(Size picture, Seq<(PictureTile Tile, IRenderedFrame Frame)> tiles) {
        static HashSet<(int X, int Y)> Corners(Rectangle area) => [(area.Left, area.Top), (area.Right, area.Top), (area.Left, area.Bottom), (area.Right, area.Bottom)];

        Rectangle bounds = new(System.Drawing.Point.Empty, picture);
        return Fault.Unless(Viewports.ContainsPixels(bounds)
                && tiles.ForAll(row => Viewports.Fits(row.Tile.Drawn, picture) && Viewports.Fits(row.Tile.Area, picture) && row.Tile.Drawn.Contains(row.Tile.Area))
                && tiles.Fold(Int128.Zero, static (area, row) => area + (Int128)row.Tile.Area.Width * row.Tile.Area.Height) == (Int128)picture.Width * picture.Height
                && tiles.Fold(Corners(bounds), static (unpaired, row) => unpaired.SymmetricExcept(Corners(row.Tile.Area))).IsEmpty,
                RhinoReason.Mismatched, (picture, tiles.Map(static row => row.Tile)))
            .Map<IRenderedFrame>(_ => new TiledFrame(picture, tiles.Strict()));
    }
}

file sealed class TiledFrame(Size picture, Seq<(PictureTile Tile, IRenderedFrame Frame)> tiles) : IRenderedFrame {
    public IO<Size> Size => IO.pure(picture);

    public IO<FrameChannels> Channels
        => tiles.MapM(static row => row.Frame.Channels).Map(static held => held[0] with {
            Requested = held[0].Requested.Filter(id => held.ForAll(row => row.Requested.Exists(other => other == id))),
            Available = held.Tail.Fold(held[0].Available, static (common, row) => common.Intersect(row.Available)),
        });

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => from area in IO.lift(RenderRegion.Within(picture, region))
           from pixels in IO.lift(RenderChannel.Blank(area))
           from copied in tiles.Filter(row => row.Tile.Area.IntersectsWith(area)).IterM(row => Copied(row.Tile, row.Frame, channel, area, pixels))
           select pixels;

    private static IO<Unit> Copied(PictureTile tile, IRenderedFrame frame, RenderWindow.StandardChannels channel, Rectangle area, Memory2D<float> pixels) {
        Rectangle shared = Rectangle.Intersect(tile.Area, area);
        return frame.Read(channel, Some(shared with { X = shared.X - tile.Drawn.X, Y = shared.Y - tile.Drawn.Y })).Bind(read =>
            IO.lift(() => Fault.Unless(read.Height == shared.Height && read.Width == 4 * shared.Width
                && read.Span.TryCopyTo(pixels.Slice(shared.Y - area.Y, 4 * (shared.X - area.X), shared.Height, 4 * shared.Width).Span),
                RhinoReason.Mismatched, (tile, channel, read.Width, read.Height))));
    }
}

public interface IArchivedFrame : IRenderedFrame {
    public UInt128 Key { get; }
    public PixelExtent Extent { get; }
    public Gamut Working { get; }
    public CameraView Camera { get; }
    public Option<CameraView> PreviousCamera { get; }
    public Seq<PlaneRole> Roles { get; }
}

public sealed record FrameSequence(double Rate) {
    public Option<int> Frames { get; init; }
    public HashMap<int, Seq<IArchivedFrame>> Archives { get; private init; }

    public FrameSequence Updated(Seq<(int Number, Seq<IArchivedFrame> Sizes)> moments)
        => this with {
            Archives = moments.Fold(Archives, static (held, row) => row.Sizes.IsEmpty
                ? held.Remove(row.Number) : held.AddOrUpdate(row.Number, toSeq(row.Sizes.OrderBy(static frame => frame.Extent.Width)).Strict())),
        };
}

public sealed record RenderedView(IRenderedFrame Frame, RhinoDoc Document, CameraView Camera) {
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<Rectangle> Window { get; init; }
    public Option<DocumentStamp> Stamp { get; init; }

    public IO<Option<FrameSequence>> Shot { get; init; } = IO.pure(Option<FrameSequence>.None);
    public Option<Func<Error, IO<Unit>>> Noted { get; init; }

    internal static IO<RenderedView> Of(RhinoDoc doc, RenderJob job, RenderSession session)
        => from camera in session.Camera
           from previous in IO.lift(job.PreviousCamera.Traverse(view => session.Reframe(view, camera)).As())
           select new RenderedView(session.Frame, doc, camera) { Time = job.Time, PreviousCamera = previous, Window = Some(session.DataWindow) };
}

public sealed class RenderFrame : IRenderedFrame {
    private readonly Func<Option<RenderWindow>> _window;
    private readonly Option<(RhinoDoc Document, CameraView Camera)> _owner;
    private readonly Atom<HashMap<Guid, int>> _custom = Atom(HashMap<Guid, int>());

    private RenderFrame(Func<Option<RenderWindow>> window, Option<(RhinoDoc Document, CameraView Camera)> owner) => (_window, _owner) = (window, owner);

    public static RenderFrame Of(RenderWindow window) => new(() => Some(window), None);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<RenderFrame> Create(RhinoDoc doc, CameraView camera)
        => Scopes.Acquired(
            (from view in use(IO.lift(camera.Info))
             from window in IO.lift(() => Native.Value<Guid>(doc, session => NativeMethods.rhino_render_window_create(
                 doc.RuntimeSerialNumber, (ON_3dmView*)view.NonConstPointer(), camera.Pixels.Width, camera.Pixels.Height, session), view))
                 .Transferring(session => IO.lift(() => Conversions.Required(RenderWindow.FromSessionId(session), subject: session)), Destroy)
             select Ref(Some(window))).Bracket().OnMainThread,
            static cell => cell.Exchange(static _ => None).Bind(prior => prior.Traverse(static window => Destroy(window.SessionId)).As().Map(unit)).OnMainThread)
            .Map(cell => new RenderFrame(() => cell.Value, Some((doc, camera))));

    // --- [WINDOW]

    public IO<Size> Size => Use(static window => Fin.Succ(window.Size()));
    public Option<CameraView> View => _owner.Map(static held => held.Camera);
    internal IO<HashSet<Guid>> RequestedChannels => Use(static window => Fin.Succ(toHashSet(window.GetRequestedRenderChannels())));

    public IO<FrameChannels> Channels
        => Use(window =>
            from requested in Fin.Succ(toSeq(window.GetRequestedRenderChannels()).Strict())
            let known = (RenderChannel.Standards.Map(static channel => channel.Id) + requested + toSeq(_custom.Value.Keys)).Distinct().Strict()
            from shown in Showing(window, known)
            select new FrameChannels(requested, toHashSet((known + shown.ToSeq()).Filter(window.IsChannelAvailable)), shown));

    private static unsafe Fin<Option<Guid>> Showing(RenderWindow window, Seq<Guid> known)
        => NativeWindow(window)
            ? Native.Value<rhino_render_window>(window.SessionId, read => NativeMethods.rhino_render_window_read(window.SessionId, read), window)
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
            from needed in Fin.Succ(channels.Filter(channel => channel is RenderChannel.Custom || !window.IsChannelAvailable(channel.Id)).Distinct().Strict())
            let wireframeOwner = _owner.Filter(_ => needed.Exists(static channel => channel.Wireframe))
            from wires in wireframeOwner.Traverse(held => AddWireframe(window, held.Document, held.Camera)).As()
            from added in Calls.Each(needed.Filter(channel => wireframeOwner.IsNone || !channel.Wireframe), (channel, index) => Added(window, channel, index))
            select unit, native: channels.Exists(static channel => channel is RenderChannel.Custom)).OnMainThread;

    public IO<Unit> Show(RenderChannel channel)
        => Use(window => Set(window, channel, new() { id = channel.Id, shows = true }), channel).OnMainThread;

    public IO<(float Least, float Most)> Range(RenderWindow.StandardChannels channel)
        => Use(window => Opened(window, channel, opened => {
            (float least, float most) = (0f, 0f);
            return Fault.Unless(UnsafeNativeMethods.IRhRdkRenderWindow_IChannelEx_GetMinMaxValues(opened.ConstPointer(), ref least, ref most), RhinoReason.Declined, channel)
                .Map(_ => (least, most));
        }));

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use(window => from area in RenderRegion.Within(window.Size(), region)
                         from pixels in RenderChannel.Blank(area)
                         from read in Filled(window, new(channel), area, pixels.Span)
                         select pixels);

    public IO<T> Read<T>(RenderWindow.StandardChannels channel, Rectangle region, Func<Action<Span<float>>, T> build)
        => Use(window => RenderRegion.Within(window.Size(), region).Bind(area => Read(window, new(channel), area, build)));

    private static Fin<T> Read<T>(RenderWindow window, RenderChannel.Standard channel, Rectangle area, Func<Action<Span<float>>, T> build) {
        int thread = Environment.CurrentManagedThreadId;
        Option<RenderWindow> active = Some(window);
        try {
            return Try.lift(() => build(Fill)).Run();
        } finally {
            active = None;
        }

        void Fill(Span<float> pixels) {
            Option<RenderWindow> live = Environment.CurrentManagedThreadId == thread ? active : None;
            RenderWindow current = live.ToFin(Fault.Of(RhinoReason.Unavailable, channel)).ThrowIfFail();
            Fin<Unit> copied = pixels.Length > 0 && pixels.Length % area.Height is 0
                ? Filled(current, channel, area, pixels.AsSpan2D(area.Height, pixels.Length / area.Height))
                : Fault.Of(RhinoReason.Mismatched, (channel, area, pixels.Length));
            _ = copied.ThrowIfFail();
        }
    }

    private static Fin<Unit> Filled(RenderWindow window, RenderChannel.Standard channel, Rectangle region, Span2D<float> pixels) {
        int lanes = channel.PixelBytes / sizeof(float);
        bool packed = !channel.Wireframe && pixels.Width == (long)region.Width * lanes;
        if (lanes is not (1 or 3 or 4) || pixels.Height != region.Height || (!packed && pixels.Width != 4L * region.Width))
            return Fault.Of(RhinoReason.Mismatched, (channel, region, pixels.Width, pixels.Height));
        using SpanOwner<float> buffer = packed ? SpanOwner<float>.Empty : SpanOwner<float>.Allocate(checked(region.Width * region.Height * lanes));
        Span2D<float> samples = packed ? pixels : buffer.Span.AsSpan2D(region.Height, region.Width * lanes);
        Fin<Unit> read = NativeWindow(window)
            ? channel.CopyTo(window, region, samples)
            : Copied(Opened(window, channel.Channel, opened => RenderChannel.Stored(opened, region)), samples, region.Width);
        for (int row = 0; read.IsSucc && !packed && row < region.Height; row++)
            RenderChannel.Widen(samples.GetRowSpan(row), pixels.GetRowSpan(row), channel.Wireframe);
        return read;
    }

    private static Fin<Unit> Copied(Fin<Memory2D<float>> read, Span2D<float> target, int width)
        => read switch {
            Fin<Memory2D<float>>.Succ(var samples) when samples.Width == target.Width && samples.Height == target.Height && samples.Span.TryCopyTo(target) => unit,
            Fin<Memory2D<float>>.Succ(var samples) when samples.Height == target.Height && samples.Width == 4L * width && target.Width == 3L * width
                && samples.Span.TryGetSpan(out Span<float> rgba) && target.TryGetSpan(out Span<float> rgb)
                && rgba.AsSpan2D(0, rgba.Length / 4, 3, 1).TryCopyTo(rgb) => unit,
            Fin<Memory2D<float>>.Succ(var samples) => Fault.Of(RhinoReason.Mismatched, (samples.Width, samples.Height, target.Width, target.Height)),
            _ => read.Map(static _ => unit),
        };

    public IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Option<Rectangle> region = default)
        => Use(window => RenderRegion.Within(window.Size(), region).Bind(area => channel.Read<byte>(window, area)), channel);

    public IO<Unit> Write(RenderWindow.StandardChannels channel, Rectangle region, ReadOnlyMemory2D<float> pixels) {
        RenderChannel.Standard standard = new(channel);
        return Use(window => NativeWindow(window) && !standard.Wireframe
            ? standard.Write(window, region, pixels)
            : Opened(window, channel, opened => RenderChannel.Written(opened, region, pixels, channel)));
    }

    public IO<Unit> Write(RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Use(window => channel.Write(window, region, pixels), channel);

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
        return Use(window => RenderChannel.Block<byte>((region, output), region, output.PixelBytes, pixels => Ran(window, stated, pixels), window), output).OnMainThread;
    }

    // --- [FILES]

    public unsafe IO<Unit> Write(FilePath path, bool alpha = false, Option<Guid> renderer = default) {
        rhino_render_file file = path.Extension == Some(FrameFile.Extension)
            ? new() { frame_buffer = true } : new() { renderer = Conversions.Unset(renderer), saves_alpha = alpha };
        return Use(window => !NativeWindow(window)
            ? Try.lift(() => window.SaveRenderImageAs(path, Conversions.Unset(renderer), alpha)).Run()
            : Native.Value<rhino_render_file_result>(path, result => Native.Sent(path, text => Saved(window, file with { filename = text }, result)), window)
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
        => NativeMethods.rhino_render_window_save(window.SessionId, &file, result);

    // --- [INTEROP]

    private Fin<Unit> Matches(RenderChannel channel)
        => Fault.Unless(_custom.Value.Find(channel.Id).ForAll(size => size == channel.PixelBytes), RhinoReason.Mismatched, channel);

    private IO<T> Use<T>(Func<RenderWindow, Fin<T>> operate, RenderChannel channel)
        => Use(window => Matches(channel).Bind(_ => operate(window)), native: true);

    private IO<T> Use<T>(Func<RenderWindow, Fin<T>> operate, bool native = false) {
        IO<T> read = IO.lift(() => _window().Filter(static held => held.ConstPointer() != nint.Zero)
            .ToFin(Fault.Of(RhinoReason.Unavailable, typeof(RenderFrame))).Bind(window => {
                try {
                    return native && !NativeWindow(window) ? Fault.Of(RhinoReason.Unsupported, typeof(RenderFrame)) : operate(window);
                } finally {
                    GC.KeepAlive(window);
                }
            }));
        return _owner.IsSome ? read.OnMainThread : read;
    }

    private static bool NativeWindow(RenderWindow window) => Native.Available && window.SessionId != Guid.Empty;

    private Fin<Unit> Added(RenderWindow window, RenderChannel channel, int index) {
        Guid id = channel.Id;
        return channel switch {
            RenderChannel.Standard {
                Channel: RenderWindow.StandardChannels.BackgroundLuminanceRed
                or RenderWindow.StandardChannels.BackgroundLuminanceGreen or RenderWindow.StandardChannels.BackgroundLuminanceBlue
            } =>
                NativeWindow(window) ? Set(window, channel, new() { id = id, pixel_size = sizeof(float) })
                    : Fault.Unless(UnsafeNativeMethods.Rdk_RenderWindow_AddChannel(window.ConstPointer(), ref id, sizeof(float)), RhinoReason.Declined, channel, index),
            RenderChannel.Standard { Channel: var standard } =>
                Fault.Unless(window.AddChannel(standard), RhinoReason.Declined, channel, index),
            RenderChannel.Custom { PixelSize: var size } => Fault.Unless(id != Guid.Empty && size > 0, RhinoReason.OutOfRange, channel, index)
                .Bind(_ => Matches(channel))
                .Bind(_ => Set(window, channel, new() { id = id, pixel_size = (uint)int.Max(size, sizeof(float)) }))
                .Map(_ => ignore(_custom.Swap(known => known.TryAdd(id, size)))),
        };
    }

    private static unsafe Fin<Unit> Set(RenderWindow window, RenderChannel channel, rhino_render_channel stated)
        => Native.Value<Unit>(channel, _ => Native.Sent<rhino_render_channel, rhino_status>(stated, row => NativeMethods.rhino_render_window_channel_set(window.SessionId, row)), window);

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

    private static IO<Unit> Destroy(Guid session)
        => IO.lift(() => RenderSession.Command(session, rhino_render_session_command.dispose)) | @catch(static error => error.Only(RhinoReason.Missing), unitIO);

    private static unsafe rhino_status Ran(RenderWindow window, rhino_effect_run run, rhino_pixels* pixels) => NativeMethods.rhino_render_effects_run(window.SessionId, &run, pixels);
}
