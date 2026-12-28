using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderStatus {
    Quiescent = (int)rhino_render_session_status.quiescent,
    Initializing = (int)rhino_render_session_status.initializing,
    Rendering = (int)rhino_render_session_status.rendering,
    Paused = (int)rhino_render_session_status.paused,
    Completed = (int)rhino_render_session_status.completed,
    Canceled = (int)rhino_render_session_status.canceled,
    Aborted = (int)rhino_render_session_status.aborted,
    Failed = (int)rhino_render_session_status.failed,
    Reusing = (int)rhino_render_session_status.reusing,
    Disposed = (int)rhino_render_session_status.disposed,
    Deleted = (int)rhino_render_session_status.deleted,
    Waiting = (int)rhino_render_session_status.waiting,
}

public enum SessionControl {
    Pause = (int)rhino_render_session_command.pause,
    Resume = (int)rhino_render_session_command.resume,
    Stop = (int)rhino_render_session_command.stop,
    Close = (int)rhino_render_session_command.close,
}

public sealed record RenderSessionState(RenderStatus Status, bool Canceled, Guid Renderer, NodaTime.Duration Elapsed, bool Valuable, bool CanPause) {
    [Description("Whether the render has begun and has not ended, a paused one included")]
    public bool Runs => Status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused or RenderStatus.Waiting;

    internal bool Open => Runs || Status is RenderStatus.Quiescent;
}

[Description("One render, from its start until its window is closed: the picture so far, how far it is, and the job it draws")]
public sealed unsafe record RenderSession {
    private readonly uint _document;

    private RenderSession(Guid id, uint document, RenderFrame frame, Rectangle dataWindow) => (Id, _document, Frame, DataWindow) = (id, document, frame, dataWindow);

    public Guid Id { get; }
    public RenderFrame Frame { get; }
    public Rectangle DataWindow { get; init; }

    [Description("The job this is a render of. None for one that Rhino or another plug-in started")]
    public Option<RenderJob> Job { get; init; }

    [Description("Which tile of the picture it draws, where the job is cut into tiles")]
    public Option<(int Index, int Count)> Tile { get; init; }
    internal Option<CameraView> SourceCamera { get; init; }
    internal Func<CameraView, Fin<CameraView>> Placed { get; init; } = Fin.Succ;

    public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(_document));

    public HostEvent<Unit> Changed(RenderWindowChange change) => RenderEvents.WindowChanged(Id, change);

    public IO<CameraView> Camera
        => SourceCamera.Match(
            Some: camera => Frame.Size.Bind(size => IO.lift(camera.Sized(size))),
            None: () => NativeCamera).OnMainThread;

    public IO<CameraView> Reframe(CameraView camera) => Camera.Bind(actual => IO.lift(Reframe(camera, actual)));

    internal Fin<CameraView> Reframe(CameraView camera, CameraView actual) => Placed(camera.In(actual.Unit)).Bind(view => view.Sized(actual.Pixels));

    private IO<CameraView> NativeCamera
        => (from document in IO.lift(() => Document.ToFin(Fault.Of(RhinoReason.Missing, _document)))
            from viewport in use(static () => new ViewportInfo())
            from view in IO.lift(() => Native.Value<rhino_render_window>(Id, read => {
                read->view.viewport = (ON_Viewport*)Interop.NativeNonConstPointer(viewport);
                return HostNative.rhino_render_window_read(Id, read);
            }, viewport).Map(static read => read.view))
            from size in Frame.Size
            from camera in IO.lift(CameraView.Of(viewport, size, document.ModelUnits,
                Some(new FocalBlur((ViewInfoFocalBlurModes)view.blur, view.blur_distance, view.blur_aperture, view.blur_jitter, view.blur_samples))))
            select camera).Bracket();

    public IO<RenderSessionState> State
        => Rows(new() { id = Id }).Bind(rows => IO.lift(rows.Head.ToFin(Fault.Of(RhinoReason.Missing, Id)).Bind(static row => Conversions.Known((RenderStatus)row.status).Map(status =>
            new RenderSessionState(status, row.canceled, row.renderer, NodaTime.Duration.FromSeconds(row.elapsed_seconds), row.valuable, row.can_pause)))));

    public IO<Option<RenderSessionState>> Control(SessionControl control) {
        IO<Unit> commanded = IO.lift(() => Command(Id, (rhino_render_session_command)control)).OnMainThread;
        return State.Bind(state => (control, state.Status) switch {
            (SessionControl.Close, _) => commanded.Map(static _ => Option<RenderSessionState>.None),
            (SessionControl.Pause, RenderStatus.Paused) => IO.pure(Some(state)),
            (SessionControl.Resume, not RenderStatus.Paused) when state.Open => IO.pure(Some(state)),
            (SessionControl.Stop, _) when !state.Open => IO.pure(Some(state)),
            (SessionControl.Pause or SessionControl.Resume, _) when !state.Open => IO.fail<Option<RenderSessionState>>(Fault.Of(RhinoReason.Unavailable, (Id, state.Status))),
            (SessionControl.Pause, _) when !state.CanPause => IO.fail<Option<RenderSessionState>>(Fault.Of(RhinoReason.Unsupported, (Id, state.Status))),
            _ => commanded.Bind(_ => State.Map(Some)),
        });
    }

    internal static Fin<Unit> Command(Guid session, rhino_render_session_command command)
        => Native.Value<Unit>(session, _ => HostNative.rhino_render_session_control(session, command));

    // --- [LOOKUP]

    public static IO<Option<RenderSession>> Find(Guid session) => Rows(new() { id = session }).Map(static rows => rows.Head.Bind(Opened)).OnMainThread;

    public static IO<Seq<RenderSession>> Of(Renderer renderer = default, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
        => Listed(renderer, document, includeQuiescent, includeInitializing).Map(static rows => rows.Choose(Opened).Strict()).OnMainThread;

    public static IO<Option<RenderSession>> Latest(Renderer renderer = default, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
        => Listed(renderer, document, includeQuiescent, includeInitializing).Bind(rows => End(rows, static row => row.newest, static row => row.oldest)).OnMainThread;

    public static IO<Option<RenderSession>> Oldest(Renderer renderer = default, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
        => Listed(renderer, document, includeQuiescent, includeInitializing).Bind(rows => End(rows, static row => row.oldest, static row => row.newest)).OnMainThread;

    private static IO<Option<RenderSession>> End(Seq<rhino_render_session> rows, Func<rhino_render_session, bool> wanted, Func<rhino_render_session, bool> opposite)
        => IO.lift((rows.Find(wanted), rows.Count is 1 ? rows : rows.Filter(row => !opposite(row)).Strict()) switch {
            ( { IsSome: true } marked, _) => Fin.Succ(marked),
            (_, { Count: <= 1 } left) => left.Head,
            (_, var left) => Fault.Of(RhinoReason.Unsupported, left.Map(static row => row.id)),
        }).Map(static found => found.Bind(Opened));

    private static IO<Seq<rhino_render_session>> Listed(Renderer renderer, Option<RhinoDoc> document, bool includeQuiescent, bool includeInitializing)
        => from id in renderer.Id
           from documents in IO.lift(() => document.Match(Some: static doc => Seq(doc.RuntimeSerialNumber),
               None: static () => toSeq(RhinoDoc.OpenDocuments(includeHeadless: true)).Map(static doc => doc.RuntimeSerialNumber).Add(0u)).Strict())
           from rows in documents.MapM(serial => Rows(new() { renderer = id, document = serial, quiescent = includeQuiescent, initializing = includeInitializing }))
           select toSeq(rows.Bind(identity).DistinctBy(static row => row.id)).Strict();

    private static Option<RenderSession> Opened(rhino_render_session row)
        => Optional(RenderWindow.FromSessionId(row.id))
            .Map(window => RenderJob.Described(new RenderSession(row.id, row.document, RenderFrame.Of(window), new Rectangle(System.Drawing.Point.Empty, window.Size()))));

    private static IO<Seq<rhino_render_session>> Rows(rhino_render_session_request request)
        => (IO.lift(() => Native.Rows<rhino_render_session, rhino_render_session>(request.id, identity, rows => Called(request, rows)))
            | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<rhino_render_session>()))).As().OnMainThread;

    private static rhino_status Called(rhino_render_session_request request, rhino_rows* rows) => HostNative.rhino_render_sessions_read(&request, *rows);
}
