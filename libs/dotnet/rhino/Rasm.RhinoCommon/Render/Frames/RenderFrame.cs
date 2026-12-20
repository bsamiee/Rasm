using System.Drawing;
using System.Globalization;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Storage.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum EffectStages {
    None = (int)rhino_render_stage_flags.none,
    Early = (int)rhino_render_stage_flags.early,
    ToneMapping = (int)rhino_render_stage_flags.tone_mapping,
    Late = (int)rhino_render_stage_flags.late,
    Gamma = (int)rhino_render_stage_flags.gamma,
    All = Early | ToneMapping | Late | Gamma,
}

public interface IRenderedFrame {
    public IO<Size> Size { get; }
    public IO<FrameChannels> Channels { get; }
    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default);
    public IO<Unit> Write(FrameSave save, FilePath path);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectRun(Rectangle Region, Guid Showing, RenderChannel Output) {
    public EffectStages Stages { get; init; } = EffectStages.All;
    public PostEffectExecuteContexts Context { get; init; } = PostEffectExecuteContexts.ProductionRendering;
    public PostEffectHistograms Histograms { get; init; }
    public bool Rendering { get; init; }
}

public sealed record FrameAdjustment(float Gamma, Dithering.Methods Dither) {
    public bool GammaEnabled { get; init; } = true;
}

public closed record FrameSave {
    public sealed record Image(FileExtension Extension, bool Alpha = false, Option<Guid> Renderer = default) : FrameSave;
    public sealed record Frame : FrameSave;
    public sealed record Encoded(FileExtension Extension, Func<IRenderedFrame, Stream, IO<Unit>> Encode) : FrameSave {
        internal IO<Unit> Written(IRenderedFrame frame, FilePath path)
            => FilePublication.Write(path, stream => Encode(frame, stream), FileWriteMode.CreateNew);
    }

    private static FileExtension Rimage { get; } = FileExtension.Create(".rimage");

    public Seq<NamePart> Parts { get; init; }

    public StagedFile Staged(IRenderedFrame frame) => new(Parts, Suffix, path => frame.Write(this, path));

    internal FileExtension Suffix
        => this switch {
            Image { Extension: var extension } => extension,
            Frame => Rimage,
            Encoded { Extension: var extension } => extension,
        };
}

public sealed record FramePrint(IRenderedFrame Frame, RhinoDoc Document, CameraView Camera) {
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<Rectangle> Window { get; init; }

    public static FramePrint Of(TakeFrame take) => new(take.Session.Frame, take.Document, take.Camera) {
        Time = take.Moment.Time, PreviousCamera = take.PreviousCamera, Window = Some(take.Session.DataWindow),
    };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RenderFrame : IRenderedFrame {

    // --- [WINDOWS]

    private readonly Either<RenderWindow, Atom<Option<(RenderWindow Window, RhinoDoc Document, CameraView Camera)>>> _window;

    private RenderFrame(Either<RenderWindow, Atom<Option<(RenderWindow Window, RhinoDoc Document, CameraView Camera)>>> window) => _window = window;

    public static RenderFrame Of(RenderWindow window) => new(window);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<RenderFrame> Create(RhinoDoc doc, CameraView camera)
        => Scopes.Acquired(
                (from view in use(IO.lift(camera.Info))
                 from session in IO.lift(() => Native.Value<Guid>(doc, session => Created(doc, view, camera.Pixels, session), view))
                 from window in IO.lift(() => Conversions.Required(RenderWindow.FromSessionId(session), subject: session))
                     .Catch(error => Destroy(session).MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<RenderWindow>(error)).As()
                 select Atom(Some((Window: window, Document: doc, Camera: camera)))).Bracket().OnMainThread,
                static cell => (from held in IO.lift(() => cell.Value)
                                from cleared in IO.lift(() => cell.Swap(static _ => None))
                                from destroyed in held.Traverse(owned => Destroy(owned.Window.SessionId)).As()
                                select unit).OnMainThread)
            .Map(static cell => new RenderFrame(cell));

    // --- [STATE]

    public IO<Size> Size => Use(static (window, _) => Fin.Succ(window.Size()));

    internal IO<HashSet<Guid>> RequestedChannels => Use(static (window, _) => Fin.Succ(toHashSet(window.GetRequestedRenderChannels())));

    public IO<FrameChannels> Channels
        => Use(static (window, _) =>
            from requested in Fin.Succ(toSeq(window.GetRequestedRenderChannels()).Strict())
            let known = (RenderChannel.Standards.Map(static channel => channel.Id) + requested).Distinct().Strict()
            from shown in Showing(window, known)
            select new FrameChannels(requested, toHashSet((known + shown.ToSeq()).Filter(window.IsChannelAvailable)), shown));

    private static unsafe Fin<Option<Guid>> Showing(RenderWindow window, Seq<Guid> known)
        => Native.Available && window.SessionId != Guid.Empty
            ? Native.Value<Guid>(window.SessionId, channel => HostNative.rhino_render_window_channel_shown(window.SessionId, channel), window).Map(Conversions.Present)
            : known.Find(window.IsChannelShown);

    private IO<RhinoDoc> Document
        => Use(static (window, owner) => Fin.Succ((window.SessionId, Document: owner.Map(static held => held.Document))))
            .Bind(static row => row.Document.Map(static doc => IO.pure(doc)).IfNone(() => RenderSession.Find(row.SessionId)
                .Bind(found => IO.lift(found.Bind(static held => held.Document).ToFin(Fault.Of(RhinoReason.Unavailable, row.SessionId))))));

    public IO<FrameAdjustment> Adjustment
        => Document.Bind(static doc => RenderSettingsSource.Read(doc, static settings =>
            from workflow in use(() => settings.LinearWorkflow)
            from dithering in use(() => settings.Dithering)
            select Current(workflow, dithering))).OnMainThread;

    public IO<Unit> Adjust(params Seq<Step<FrameAdjustment>> steps)
        => Document.Bind(doc => RenderSettingsSource.Edit(doc, Step.Write<RenderSettings>(settings => Adjusted(settings, steps)))).OnMainThread;

    private static IO<Unit> Adjusted(RenderSettings settings, Seq<Step<FrameAdjustment>> steps)
        => (from workflow in use(() => settings.LinearWorkflow)
            from dithering in use(() => settings.Dithering)
            from next in EditStage.InPlace<FrameAdjustment>().Apply(Current(workflow, dithering), steps)
            from valid in IO.lift(Fault.Unless(next.Gamma is > 0f and < float.PositiveInfinity && Enum.IsDefined(next.Dither), RhinoReason.OutOfRange, next))
            from gamma in IO.lift(() => ignore((workflow.PostProcessGamma, workflow.PostProcessGammaOn) = (next.Gamma, next.GammaEnabled)))
            from dithered in IO.lift(() => dithering.Enabled = next.Dither is not Dithering.Methods.None)
            from method in when(dithered, IO.lift(() => ignore(dithering.Method = next.Dither))).As()
            select unit).Bracket();

    private static FrameAdjustment Current(LinearWorkflow workflow, Dithering dithering)
        => new(workflow.PostProcessGamma, dithering.Enabled ? dithering.Method : Dithering.Methods.None) { GammaEnabled = workflow.PostProcessGammaOn };

    public IO<Unit> Rendering(bool on) => Use((window, _) => Try.lift(() => window.SetIsRendering(on)).Run());

    public IO<Unit> Progress(string text, float fraction)
        => Use((window, _) => Fault.Unless(fraction is >= 0f and <= 1f, RhinoReason.OutOfRange, fraction)
            .Bind(_ => Try.lift(() => window.SetProgress(text, fraction)).Run()));

    public IO<Unit> Invalidate(Option<Rectangle> region = default)
        => Use((window, _) => region.Match(
            Some: area => Fault.Unless(RenderRegion.Fits(area, window.Size()), RhinoReason.OutOfRange, area)
                .Bind(_ => Try.lift(() => window.InvalidateArea(area)).Run()),
            None: () => Try.lift(window.Invalidate).Run()));

    public IO<Unit> Output(Rectangle region)
        => Use((window, _) => Fault.Unless(RenderRegion.Fits(region, window.Size()), RhinoReason.OutOfRange, region)
            .Bind(_ => Try.lift(() => window.SetRenderOutputRect(region)).Run()));

    // --- [CHANNELS]

    public IO<Unit> Add(params Seq<RenderChannel> channels)
        => Use((window, owner) =>
            from missing in Fin.Succ(channels.Filter(channel => !window.IsChannelAvailable(channel.Id)).Distinct().Strict())
            let wired = owner.Filter(_ => missing.Exists(static channel => channel.Wireframe))
            from wires in wired.Traverse(held => Wired(window, held.Document, held.Camera)).As()
            from added in Calls.Each(missing.Filter(channel => wired.IsNone || !channel.Wireframe), (channel, index) => Added(window, channel, index))
            select unit).OnMainThread;

    public IO<Unit> Show(RenderChannel channel)
        => Use((window, _) => Native.Value<byte>(channel, _ => HostNative.rhino_render_window_channel_show(window.SessionId, channel.Id), window).Map(static _ => unit))
            .OnMainThread;

    public IO<(float Least, float Most)> Range(RenderWindow.StandardChannels channel) => Use((window, _) => Opened(window, channel, static opened => Fin.Succ(Ends(opened))));

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use((window, _) => Interleaved(window, channel, region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    public IO<Memory2D<float>> ReadSamples(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use((window, _) => Samples(window, channel, region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    internal IO<PixelFrame> ReadColor(PixelExtent extent, PixelContent content)
        => Use((window, _) =>
            from area in Fault.Unless(window.Size() == new Size(extent.Width, extent.Height), RhinoReason.Unavailable, extent)
                .Map(_ => new Rectangle(0, 0, extent.Width, extent.Height))
            let channel = new RenderChannel.Standard(RenderWindow.StandardChannels.RGBA)
            from frame in Native.Available && window.SessionId != Guid.Empty
                ? Try.lift(() => new PixelFrame(default, extent, extent, content, block =>
                    ignore(RenderChannel.Read(channel, Source(window, channel.Id), area, block).ThrowIfFail()))).Run()
                : Interleaved(window, channel.Channel, area).Map(read => FrameLayers.Framed(read, content, extent, extent))
            select frame);

    public IO<bool> Has(RenderChannel channel) => Use((window, _) => Fin.Succ(window.IsChannelAvailable(channel.Id)));

    public IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Option<Rectangle> region = default)
        => Use((window, _) => RenderChannel.Pixels(channel, Source(window, channel.Id), region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    public IO<Unit> Write(RenderWindow.StandardChannels channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => Use((window, _) => Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Pixels(new RenderChannel.Standard(channel), Source(window, RenderWindow.ChannelId(channel)), region, pixels)
            : Opened(window, channel, opened => RenderChannel.Written(opened, region, pixels)));

    public IO<Unit> Write(RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory2D<byte> pixels) => Use((window, _) => RenderChannel.Pixels(channel, Source(window, channel.Id), region, pixels));

    public unsafe IO<Memory2D<byte>> Run(EffectRun run)
        => Use((window, _) => RenderChannel.Block(run, run.Region, run.Output.PixelBytes, None, pixels => Ran(window, run, pixels), window)).OnMainThread;

    // --- [FILES]

    public IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, FileOutput output, FrameSave save, params Seq<FrameSave> more)
        => Published(doc, output, save.Cons(more).Map(each => each.Staged(this)));

    public static IO<Seq<(OutputName Name, FilePath Path)>> Published(RhinoDoc doc, FileOutput output, Seq<StagedFile> files)
        => from named in output.Resolve(doc, files.Map(file => new OutputName(output.Scope + file.Parts, output.Version, [], None, file.Extension)))
           from rows in IO.lift(named.Zip(files).Traverse(static pair => NamePart.From(Guid.CreateVersion7().ToString("N", CultureInfo.InvariantCulture))
               .Map(scratch => (Target: pair.First.Path, Staged: pair.First.Path.Folder[scratch, pair.Second.Extension], pair.Second.Write))).As())
           from published in (from written in rows.MapM(static row => row.Write(row.Staged))
                              from together in FilePublication.Together(rows.Map(static row => (row.Staged, row.Target)), output.Mode)
                              select unit).Ensuring(rows.MapM(static row => IO.lift(() => File.Delete(row.Staged))).Map(static _ => unit))
           select named;

    public unsafe IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Image { Renderer: var renderer, Alpha: var alpha } => Filed(path, renderer, (window, text, result) =>
                HostNative.rhino_render_window_save(window.SessionId, text, Conversions.Unset(renderer), alpha, result)),
            FrameSave.Frame => Filed(path, None, (window, text, result) => HostNative.rhino_render_frame_write(window.SessionId, text, result)),
            FrameSave.Encoded encoded => encoded.Written(this, path),
        };

    private unsafe IO<Unit> Filed(FilePath path, Option<Guid> renderer, FileWrite write)
        => Use((window, _) => Native.Value<rhino_render_file_result>(path, result => Native.Sent(path, text => write(window, text, result)), window)
            .Bind(Conversions.Known)
            .Bind(written => written switch {
                rhino_render_file_result.success => Fin.Succ(unit),
                rhino_render_file_result.wrong_renderer => Fault.Of(RhinoReason.Mismatched, (path, renderer, written)),
                rhino_render_file_result.open_read_fail or rhino_render_file_result.read_fail or rhino_render_file_result.read_exception =>
                    Fault.Of(RhinoReason.Unreadable, (path, written)),
                rhino_render_file_result.open_write_fail or rhino_render_file_result.write_fail or rhino_render_file_result.write_exception =>
                    Fault.Of(RhinoReason.Unwritable, (path, written)),
            }))
            .OnMainThread;

    private delegate rhino_status FileWrite(RenderWindow window, rhino_text name, rhino_render_file_result* result);

    // --- [INTEROP]

    private IO<T> Use<T>(Func<RenderWindow, Option<(RhinoDoc Document, CameraView Camera)>, Fin<T>> operate)
        => _window.Match(
            Left: borrowed => IO.lift(() => Operated(Some(borrowed), None, operate)),
            Right: owned => owned.ValueIO.Bind(held => IO.lift(() =>
                Operated(held.Map(static row => row.Window), held.Map(static row => (row.Document, row.Camera)), operate))).OnMainThread);

    private static Fin<T> Operated<T>(
        Option<RenderWindow> found, Option<(RhinoDoc Document, CameraView Camera)> owner, Func<RenderWindow, Option<(RhinoDoc Document, CameraView Camera)>, Fin<T>> operate)
        => found.Bind(static window => window.SessionId == Guid.Empty ? Some(window) : Optional(RenderWindow.FromSessionId(window.SessionId))).Match(
            Some: window => Kept(operate(window, owner), window),
            None: static () => Fault.Of(RhinoReason.Unavailable, typeof(RenderFrame)));

    private static Fin<T> Kept<T>(Fin<T> answer, RenderWindow window) {
        GC.KeepAlive(window);
        return answer;
    }

    private static Fin<Unit> Added(RenderWindow window, RenderChannel channel, int index)
        => channel switch {
            RenderChannel.Standard { Channel: var standard } => Fault.Unless(window.AddChannel(standard), RhinoReason.Declined, channel, index),
            RenderChannel.Custom custom => Fault.Unless(custom.PixelSize > 0, RhinoReason.OutOfRange, custom, index)
                .Bind(_ => Native.Value<byte>(custom, _ => HostNative.rhino_render_window_channel_add(window.SessionId, custom.Id, (uint)custom.PixelSize), window))
                .Map(static _ => unit),
        };

    private static Fin<Unit> Wired(RenderWindow window, RhinoDoc doc, CameraView camera)
        => camera.Projection()
            .Bind(projection => Try.lift(() => Wires(window, doc, projection, camera.Pixels)).Run())
            .Bind(added => Fault.Unless(added, RhinoReason.Declined, (doc.RuntimeSerialNumber, camera.Pixels)));

    private static bool Wires(RenderWindow window, RhinoDoc doc, ViewportInfo projection, Size pixels) {
        using (projection)
            return window.AddWireframeChannel(doc, projection, pixels, new Rectangle(System.Drawing.Point.Empty, pixels));
    }

    private static Fin<T> Opened<T>(RenderWindow window, RenderWindow.StandardChannels channel, Func<RenderWindow.Channel, Fin<T>> read) {
        using RenderWindow.Channel? opened = window.OpenChannel(channel);
        return Conversions.Required(opened, subject: channel).Bind(read);
    }

    private static (float Least, float Most) Ends(RenderWindow.Channel channel) {
        channel.GetMinMaxValues(out float least, out float most);
        return (least, most);
    }

    private static Fin<Memory2D<float>> Samples(RenderWindow window, RenderWindow.StandardChannels channel, Rectangle region)
        => Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Exact(new RenderChannel.Standard(channel), Source(window, RenderWindow.ChannelId(channel)), region)
            : Opened(window, channel, opened => RenderChannel.Exact(opened, region));

    private static Fin<Memory2D<float>> Interleaved(RenderWindow window, RenderWindow.StandardChannels channel, Rectangle region)
        => Samples(window, channel, region).Bind(exact => RenderChannel.Interleaved(region.Width, [exact]));

    private static rhino_channel_source Source(RenderWindow window, Guid channel)
        => new() { session = window.SessionId, channel = channel, kind = rhino_channel_source_kind.window };

    private static IO<Unit> Destroy(Guid session) => unitIO.Bind(_ => Native.Available ? IO.lift(() => HostNative.rhino_render_window_destroy(session)) : IO.fail<Unit>(Native.Unavailable));

    private static unsafe rhino_status Created(RhinoDoc doc, ViewInfo view, Size pixels, Guid* session) {
        rhino_render_view held = Viewed(view);
        return HostNative.rhino_render_window_create(doc.RuntimeSerialNumber, &held, pixels.Width, pixels.Height, session);
    }

    internal static unsafe rhino_render_view Viewed(ViewInfo view)
        => new() {
            viewport = (void*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode,
            blur_distance = view.FocalBlurDistance,
            blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter,
            blur_samples = view.FocalBlurSampleCount,
        };

    private static unsafe rhino_status Ran(RenderWindow window, EffectRun run, rhino_pixels* pixels) {
        rhino_effect_run spec = new() {
            showing_channel = run.Showing,
            output_channel = run.Output.Id,
            stages = (rhino_render_stage_flags)run.Stages,
            context = (rhino_effect_context)run.Context,
            histograms = (rhino_effect_histogram_flags)run.Histograms,
            rendering = run.Rendering,
        };
        return HostNative.rhino_render_effects_run(window.SessionId, &spec, pixels);
    }
}
