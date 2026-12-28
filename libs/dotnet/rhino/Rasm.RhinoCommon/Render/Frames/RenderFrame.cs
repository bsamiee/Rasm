using System.ComponentModel;
using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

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
    public IRenderedFrame Source => this;
    public Option<CameraView> View => None;
    [Description("What the numbers in its object and material channels stand for, once the picture is captured or saved with them")]
    public Option<Seq<RenderOwnerId>> Owners => None;
    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default);
    public IO<Unit> Write(FrameSave save, FilePath path) => save.Written(this, path);
}

[Description("Files of the frames of a shot by number, each with every size it was saved at. Effects that read other frames than the one they draw take them from here")]
public sealed record FrameSequence([property: Description("Frames a second")] double Rate, HashMap<int, Seq<FilePath>> Files);

[Description("A finished picture with the model and the camera it shows")]
public sealed record RenderedView(IRenderedFrame Frame, RhinoDoc Document, CameraView Camera) {
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<Rectangle> Window { get; init; }

    [Description("Reads the shot the picture is a frame of")]
    public IO<Option<FrameSequence>> Shot { get; init; } = IO.pure(Option<FrameSequence>.None);

    internal static IO<RenderedView> Of(RhinoDoc doc, RenderJob job, RenderSession session)
        => from camera in session.Camera
           from previous in IO.lift(job.PreviousCamera.Traverse(view => session.Reframe(view, camera)).As())
           select new RenderedView(session.Frame, doc, camera) { Time = job.Time, PreviousCamera = previous, Window = Some(session.DataWindow) };
}

public sealed record EffectRun(Rectangle Region, Guid Showing, RenderChannel Output) {
    public EffectStages Stages { get; init; } = EffectStages.All;
    public PostEffectExecuteContexts Context { get; init; } = PostEffectExecuteContexts.ProductionRendering;
    public PostEffectHistograms Histograms { get; init; }
    public bool Rendering { get; init; }
}

public sealed record FrameAdjustment(float Gamma, Dithering.Methods Dither) {
    public bool GammaEnabled { get; init; } = true;
}

public closed record FrameSave(FileExtension Extension) {
    public sealed record Image(FileExtension Extension, bool Alpha = false, Option<Guid> Renderer = default) : FrameSave(Extension);
    public sealed record Frame() : FrameSave(FileExtension.Create(".rimage"));
    public sealed record Encoded(FileExtension Extension, Func<IRenderedFrame, Stream, IO<Unit>> Encode) : FrameSave(Extension);

    public IO<Unit> Written(IRenderedFrame frame, FilePath path)
        => this is Encoded encoded
            ? FilePublication.Write(path, stream => encoded.Encode(frame, stream), FileWriteMode.CreateNew)
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (this, path)));

    public Seq<NamePart> Parts { get; init; }

    public StagedFile Staged(IRenderedFrame frame) => new(Parts, Extension, path => frame.Write(this, path));
}

[Description("Channels of one render window, to read into memory the caller owns while the call lasts")]
public readonly struct ChannelReader {
    private readonly RenderWindow _window;

    internal ChannelReader(RenderWindow window) => _window = window;

    public Size Size => _window.Size();

    public bool Holds(RenderChannel channel) => _window.IsChannelAvailable(channel.Id);

    [Description("Reads each pixel's samples side by side, row after row from the top")]
    public Fin<Unit> Read(RenderChannel.Standard channel, Rectangle region, Span2D<float> target)
        => Native.Available && _window.SessionId != Guid.Empty
            ? RenderChannel.Exact(channel, RenderFrame.ChannelSource(_window, channel.Id), region, target)
            : Copied(RenderFrame.Samples(_window, channel.Channel, region), target);

    private static Fin<Unit> Copied(Fin<Memory2D<float>> read, Span2D<float> target)
        => read switch {
            Fin<Memory2D<float>>.Succ(var samples) when samples.Span.TryCopyTo(target) => unit,
            Fin<Memory2D<float>>.Succ(var samples) => Fault.Of(RhinoReason.Mismatched, (samples.Width, samples.Height, target.Width, target.Height)),
            _ => read.Map(static _ => unit),
        };
}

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
            ? Native.Value<rhino_render_window>(window.SessionId, read => HostNative.rhino_render_window_read(window.SessionId, read), window)
                .Map(static read => Conversions.Present(read.shown_channel))
            : known.Find(window.IsChannelShown);

    private IO<RhinoDoc> Document
        => Use(window => Fin.Succ((window.SessionId, Document: _owner.Map(static held => held.Document))))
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
            let wired = _owner.Filter(_ => missing.Exists(static channel => channel.Wireframe))
            from wires in wired.Traverse(held => Wired(window, held.Document, held.Camera)).As()
            from added in Calls.Each(missing.Filter(channel => wired.IsNone || !channel.Wireframe), (channel, index) => Added(window, channel, index))
            select unit).OnMainThread;

    public IO<Unit> Show(RenderChannel channel)
        => Use(window => Set(window, channel, new() { id = channel.Id, shows = true })).OnMainThread;

    public IO<(float Least, float Most)> Range(RenderWindow.StandardChannels channel) => Use(window => Opened(window, channel, static opened => Fin.Succ(Ends(opened))));

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use(window => RenderRegion.Within(window.Size(), region).Bind(area => Samples(window, channel, area).Bind(exact => RenderChannel.Interleaved(area.Width, [exact]))));

    public IO<T> Read<T>(Func<ChannelReader, Fin<T>> read) => Use(window => read(new ChannelReader(window)));

    public IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Option<Rectangle> region = default)
        => Use(window => RenderChannel.Pixels(channel, ChannelSource(window, channel.Id), region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    public IO<Unit> Write(RenderWindow.StandardChannels channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => Use(window => Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Pixels(new RenderChannel.Standard(channel), ChannelSource(window, RenderWindow.ChannelId(channel)), region, pixels)
            : Opened(window, channel, opened => RenderChannel.Written(opened, region, pixels)));

    public IO<Unit> Write(RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Use(window => RenderChannel.Pixels(channel, ChannelSource(window, channel.Id), region, pixels));

    public unsafe IO<Memory2D<byte>> Run(EffectRun run)
        => Use(window => RenderChannel.Block<byte>(run, run.Region, run.Output.PixelBytes, None, pixels => Ran(window, run, pixels), window)).OnMainThread;

    // --- [FILES]

    public IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, FileOutput output, FrameSave save, params Seq<FrameSave> more)
        => Published(doc, output, save.Cons(more).Map(each => each.Staged(this)));

    public static IO<Seq<(OutputName Name, FilePath Path)>> Published(RhinoDoc doc, FileOutput output, Seq<StagedFile> files)
        => output.Address(doc).Bind(place => StagedFile.Publish(output, place, files, scopeParts: true)).Map(static published => published.Files);

    public unsafe IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Image { Renderer: var renderer, Alpha: var alpha } => Filed(path, new() { renderer = Conversions.Unset(renderer), saves_alpha = alpha }),
            FrameSave.Frame => Filed(path, new() { frame_buffer = true }),
            FrameSave.Encoded encoded => encoded.Written(this, path),
        };

    private unsafe IO<Unit> Filed(FilePath path, rhino_render_file file)
        => Use(window => Native.Value<rhino_render_file_result>(path, result => Native.Sent(path, text => Saved(window, file with { filename = text }, result)), window)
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

    private static unsafe rhino_status Saved(RenderWindow window, rhino_render_file file, rhino_render_file_result* result)
        => HostNative.rhino_render_window_save(window.SessionId, &file, result);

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
        => Native.Value<Unit>(channel, _ => Native.Sent<rhino_render_channel, rhino_status>(stated, row => HostNative.rhino_render_window_channel_set(window.SessionId, row)), window);

    private static Fin<Unit> Wired(RenderWindow window, RhinoDoc doc, CameraView camera)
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

    internal static Fin<Memory2D<float>> Samples(RenderWindow window, RenderWindow.StandardChannels channel, Rectangle region)
        => Native.Available && window.SessionId != Guid.Empty
            ? RenderChannel.Exact(new RenderChannel.Standard(channel), ChannelSource(window, RenderWindow.ChannelId(channel)), region)
            : Opened(window, channel, opened => RenderChannel.Exact(opened, region));

    internal static rhino_channel_source ChannelSource(RenderWindow window, Guid channel)
        => new() { session = window.SessionId, channel = channel, kind = rhino_channel_source_kind.window };

    private static IO<Unit> Destroy(Guid session)
        => IO.lift(() => RenderSession.Command(session, rhino_render_session_command.dispose)) | @catch(static error => error.Only(RhinoReason.Missing), unitIO);

    private static unsafe rhino_status Created(RhinoDoc doc, ViewInfo view, Size pixels, Guid* session) {
        rhino_render_view held = Captures.Viewed(view);
        return HostNative.rhino_render_window_create(doc.RuntimeSerialNumber, &held, pixels.Width, pixels.Height, session);
    }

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
