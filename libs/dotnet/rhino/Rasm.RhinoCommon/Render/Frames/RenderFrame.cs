using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Data.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum EffectStages : uint {
    None = (uint)rasm_rhino_render_stage.none,
    Early = (uint)rasm_rhino_render_stage.early,
    ToneMapping = (uint)rasm_rhino_render_stage.tone_mapping,
    Late = (uint)rasm_rhino_render_stage.late,
    Gamma = (uint)rasm_rhino_render_stage.gamma,
    All = Early | ToneMapping | Late | Gamma,
}

public interface IRenderedFrame {
    IO<Size> Size { get; }
    IO<FrameChannels> Channels { get; }
    IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default);
    IO<PixelFrame> Rendered(StackRun run);
    IO<Unit> Write(FrameSave save, FilePath path);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectRun(Rectangle Region, Guid Showing, RenderChannel Output) {
    public EffectStages Stages { get; init; } = EffectStages.All;
    public PostEffectExecuteContexts Context { get; init; } = PostEffectExecuteContexts.ProductionRendering;
    public PostEffectHistograms Histograms { get; init; }
    public bool Rendering { get; init; }
}

public closed record FrameSave {
    public sealed record Image(FileExtension Extension, bool Alpha = false, Option<Guid> Renderer = default) : FrameSave;
    public sealed record Frame : FrameSave;
    public sealed record Encoded(FileExtension Extension, Func<IRenderedFrame, Stream, IO<Unit>> Encode) : FrameSave {
        internal IO<Unit> Written(IRenderedFrame frame, FilePath path)
            => use(() => new FileStream(path, new FileStreamOptions {
                Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None, Options = FileOptions.Asynchronous,
            }))
                .Bind(stream => Encode(frame, stream).Bind(_ => IO.lift(() => stream.Flush(flushToDisk: true))))
                .Bracket();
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
    public Option<Rectangle> Window { get; init; }

    public static FramePrint Of(TakeFrame take) => new(take.Session.Frame, take.Document, take.Camera) { Time = take.Moment.Time, Window = Some(take.Session.DataWindow) };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RenderFrame : IRenderedFrame {

    // --- [WINDOWS]

    private readonly Either<RenderWindow, Atom<Option<(RenderWindow Window, RhinoDoc Document, CameraView Camera)>>> _window;

    private RenderFrame(Either<RenderWindow, Atom<Option<(RenderWindow Window, RhinoDoc Document, CameraView Camera)>>> window) => _window = window;

    public static RenderFrame Of(RenderWindow window) => new(window);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<RenderFrame> Create(RhinoDoc doc, CameraView camera)
        => Products.Acquired(
                (from view in use(IO.lift(camera.Info))
                 from address in IO.lift(() => Native.Value<nint>(doc, window => Created(doc, view, camera.Pixels, window), view))
                 select Atom(Some((Window: WrapWindow(address), Document: doc, Camera: camera)))).Bracket().OnMainThread,
                static cell => IO.lift(() => Destroyed(cell)).OnMainThread)
            .Map(static cell => new RenderFrame(cell));

    internal IO<Option<Guid>> SessionId => Use(static (window, _) => Fin.Succ(Conversions.Present(window.SessionId)));

    // --- [STATE]

    public IO<Size> Size => Use(static (window, _) => Fin.Succ(window.Size()));

    public IO<FrameChannels> Channels
        => Use(static (window, _) =>
            from requested in Fin.Succ(toSeq(window.GetRequestedRenderChannels()).Strict())
            let known = (RenderChannel.Standards.Map(static channel => channel.Id) + requested).Distinct()
            select new FrameChannels(requested, toHashSet(known.Filter(window.IsChannelAvailable)), known.Find(window.IsChannelShown)));

    public IO<Unit> Rendering(bool on) => Use((window, _) => Try.lift(fun(() => window.SetIsRendering(on))).Run());

    public IO<Unit> Output(Rectangle region) => Use((window, _) => Try.lift(fun(() => window.SetRenderOutputRect(region))).Run());

    // --- [CHANNELS]

    public IO<Unit> Add(params Seq<RenderChannel> channels) => Use((window, owner) => Added(window, owner, channels)).OnMainThread;

    public unsafe IO<Unit> Show(RenderChannel channel)
        => Use((window, _) => Native.Value<byte>(channel, _ => HostNative.rasm_rhino_render_window_channel_show((void*)WindowPointer(window), channel.Id), window).Map(static _ => unit))
            .OnMainThread;

    public IO<(float Least, float Most)> Range(RenderWindow.StandardChannels channel) => Use((window, _) => Opened(window, channel, static opened => Fin.Succ(Ends(opened))));

    // --- [PIXELS]

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => Use((window, _) => Opened(window, channel, opened => RenderChannel.Samples(opened, region.IfNone(() => new Rectangle(0, 0, opened.Width, opened.Height)))));

    public IO<Memory2D<byte>> Read(RenderChannel.Custom channel, Option<Rectangle> region = default)
        => Use((window, _) => RenderChannel.Pixels(channel, Source(window, channel), region.IfNone(() => new Rectangle(Point.Empty, window.Size()))));

    public IO<Unit> Write(RenderWindow.StandardChannels channel, Rectangle region, ReadOnlyMemory2D<float> pixels)
        => Use((window, _) => Opened(window, channel, opened => RenderChannel.Written(opened, region, pixels)));

    public IO<Unit> Write(RenderChannel.Custom channel, Rectangle region, ReadOnlyMemory2D<byte> pixels)
        => Use((window, _) => RenderChannel.Pixels(channel, Source(window, channel), region, pixels));

    public unsafe IO<Memory2D<byte>> Run(EffectRun run)
        => Use((window, _) => RenderChannel.Block(run, run.Region, run.Output.PixelBytes, None, pixels => Ran(window, run, pixels), window)).OnMainThread;

    public IO<PixelFrame> Rendered(StackRun run) => run.Rendered(this);

    // --- [FILES]

    public IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, FileOutput output, params IterableNE<FrameSave> saves)
        => Published(doc, output, toSeq(saves).Map(save => save.Staged(this)));

    public static IO<Seq<(OutputName Name, FilePath Path)>> Published(RhinoDoc doc, FileOutput output, Seq<StagedFile> files)
        => from rows in files.MapM(file => Resolved(doc, output, file)).Map(static rows => rows.Flatten())
           from published in (from written in rows.MapM(static row => row.Write(row.Staged))
                              from together in FilePublication.Together(rows.Map(static row => (row.Staged, row.Target)), output.Mode)
                              select unit).Ensuring(rows.MapM(static row => IO.lift(() => File.Delete(row.Staged))).Map(static _ => unit))
           select rows.Map(static row => (row.Name, row.Target));

    private static IO<Seq<(OutputName Name, FilePath Target, FilePath Staged, Func<FilePath, IO<Unit>> Write)>> Resolved(RhinoDoc doc, FileOutput output, StagedFile file)
        => from scoped in IO.pure(output with { Scope = output.Scope + file.Parts })
           from names in IO.lift(scoped.Names(file.Extension, 1))
           from resolved in Destinations.Resolve(doc, scoped, names)
           from rows in IO.lift(resolved.Traverse(row => NamePart.From(Guid.CreateVersion7().ToString("N", CultureInfo.InvariantCulture))
               .Map(scratch => (row.Name, Target: row.Path, Staged: row.Path.Folder[scratch, file.Extension], file.Write))).As())
           select rows;

    public unsafe IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Image { Renderer: var renderer, Alpha: var alpha } => Filed(path, renderer, (window, text, result) =>
                HostNative.rasm_rhino_render_window_save((void*)WindowPointer(window), text, Conversions.Unset(renderer), alpha, result)),
            FrameSave.Frame => Filed(path, None, (window, text, result) => HostNative.rasm_rhino_render_frame_write((void*)WindowPointer(window), text, result)),
            FrameSave.Encoded encoded => encoded.Written(this, path),
        };

    private unsafe IO<Unit> Filed(FilePath path, Option<Guid> renderer, FileWrite write)
        => Use((window, _) => Native.Value<rasm_rhino_render_file_result>(path, result => Native.Sent(path, text => write(window, text, result)), window)
            .Bind(written => written switch {
                rasm_rhino_render_file_result.success => Fin.Succ(unit),
                rasm_rhino_render_file_result.wrong_renderer => Fault.Of(RhinoReason.Mismatched, (path, renderer, written)),
                rasm_rhino_render_file_result.open_read_fail or rasm_rhino_render_file_result.read_fail or rasm_rhino_render_file_result.read_exception =>
                    Fault.Of(RhinoReason.Unreadable, (path, written)),
                rasm_rhino_render_file_result.open_write_fail or rasm_rhino_render_file_result.write_fail or rasm_rhino_render_file_result.write_exception =>
                    Fault.Of(RhinoReason.Unwritable, (path, written)),
            }))
            .OnMainThread;

    private unsafe delegate rasm_rhino_status FileWrite(RenderWindow window, rasm_rhino_text name, rasm_rhino_render_file_result* result);

    // --- [INTEROP]

    private IO<T> Use<T>(Func<RenderWindow, Option<(RhinoDoc Document, CameraView Camera)>, Fin<T>> operate)
        => _window.Match(
            Left: borrowed => IO.lift(() => Operated(Some(borrowed), None, operate)),
            Right: owned => IO.lift(() => Operated(owned.Value.Map(static held => held.Window), owned.Value.Map(static held => (held.Document, held.Camera)), operate)).OnMainThread);

    private static Fin<T> Operated<T>(
        Option<RenderWindow> found, Option<(RhinoDoc Document, CameraView Camera)> owner, Func<RenderWindow, Option<(RhinoDoc Document, CameraView Camera)>, Fin<T>> operate)
        => found.Filter(static window => WindowPointer(window) != nint.Zero).Match(
            Some: window => Kept(operate(window, owner), window),
            None: static () => Fault.Of(RhinoReason.Unavailable, typeof(RenderFrame)));

    private static Fin<T> Kept<T>(Fin<T> answer, RenderWindow window) {
        GC.KeepAlive(window);
        return answer;
    }

    private static Fin<Unit> Added(RenderWindow window, Option<(RhinoDoc Document, CameraView Camera)> owner, Seq<RenderChannel> channels)
        => from missing in Fin.Succ(channels.Filter(channel => !window.IsChannelAvailable(channel.Id)).Distinct().Strict())
           let wired = owner.Filter(_ => missing.Exists(IsWire))
           from wires in wired.Traverse(held => Wired(window, held.Document, held.Camera)).As()
           from added in Products.Each(missing.Filter(channel => wired.IsNone || !IsWire(channel)), (channel, index) => Added(window, channel, index))
           select unit;

    private static unsafe Fin<Unit> Added(RenderWindow window, RenderChannel channel, int index)
        => channel switch {
            RenderChannel.Standard { Channel: var standard } => Fault.Unless(window.AddChannel(standard), RhinoReason.Declined, channel, index),
            RenderChannel.Custom custom => Native.Value<byte>(custom, _ =>
                HostNative.rasm_rhino_render_window_channel_add((void*)WindowPointer(window), custom.Id, (uint)custom.PixelSize), window).Map(static _ => unit),
        };

    private static bool IsWire(RenderChannel channel)
        => channel is RenderChannel.Standard {
            Channel: RenderWindow.StandardChannels.WireframePointsRGBA or RenderWindow.StandardChannels.WireframeIsocurvesRGBA
                or RenderWindow.StandardChannels.WireframeCurvesRGBA or RenderWindow.StandardChannels.WireframeAnnotationsRGBA,
        };

    private static Fin<Unit> Wired(RenderWindow window, RhinoDoc doc, CameraView camera)
        => camera.Projection()
            .Bind(projection => Try.lift(() => Wires(window, doc, projection, camera.Pixels)).Run())
            .Bind(added => Fault.Unless(added, RhinoReason.Declined, (doc.RuntimeSerialNumber, camera.Pixels)));

    private static bool Wires(RenderWindow window, RhinoDoc doc, ViewportInfo projection, Size pixels) {
        using (projection) {
            return window.AddWireframeChannel(doc, projection, pixels, new Rectangle(Point.Empty, pixels));
        }
    }

    private static Fin<T> Opened<T>(RenderWindow window, RenderWindow.StandardChannels channel, Func<RenderWindow.Channel, Fin<T>> read) {
        using RenderWindow.Channel? opened = window.OpenChannel(channel);
        return Conversions.Required(opened, subject: channel).Bind(read);
    }

    private static (float Least, float Most) Ends(RenderWindow.Channel channel) {
        channel.GetMinMaxValues(out float least, out float most);
        return (least, most);
    }

    private static unsafe rasm_rhino_channel_source Source(RenderWindow window, RenderChannel.Custom channel)
        => new() { source = (void*)WindowPointer(window), channel = channel.Id, kind = rasm_rhino_channel_source_kind.window };

    private static unsafe rasm_rhino_status Created(RhinoDoc doc, ViewInfo view, Size pixels, nint* window)
        => HostNative.rasm_rhino_render_window_create(doc.RuntimeSerialNumber, (void*)ViewPointer(view), pixels.Width, pixels.Height, (void**)window);

    private static unsafe rasm_rhino_status Ran(RenderWindow window, EffectRun run, rasm_rhino_pixels* pixels) {
        rasm_rhino_effect_run spec = new() {
            showing_channel = run.Showing,
            output_channel = run.Output.Id,
            stages = (rasm_rhino_render_stage)run.Stages,
            context = (rasm_rhino_effect_context)run.Context,
            histograms = (rasm_rhino_effect_histogram)run.Histograms,
            rendering = run.Rendering,
        };
        return HostNative.rasm_rhino_render_effects_run((void*)WindowPointer(window), &spec, pixels);
    }

    private static unsafe Unit Destroyed(Atom<Option<(RenderWindow Window, RhinoDoc Document, CameraView Camera)>> cell)
        => cell.Value.Iter(held => {
            cell.Swap(static _ => None);
            HostNative.rasm_rhino_render_window_destroy((void*)WindowPointer(held.Window));
        });

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern RenderWindow WrapWindow(nint window);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint WindowPointer(RenderWindow window);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    internal static extern nint ViewPointer(ViewInfo view);
}
