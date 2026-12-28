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
    Pause,
    Resume,
    Stop,
    Close,
}

public enum RenderSetting {
    Dithering = (int)rhino_rendering_info.dithering,
    CustomReflectiveEnvironment = (int)rhino_rendering_info.custom_reflective_environment,
    RhinoSettings = (int)rhino_rendering_info.rhino_settings,
    BackgroundEnvironment = (int)rhino_rendering_info.background_environment,
    CustomSkylightEnvironment = (int)rhino_rendering_info.custom_skylight_environment,
    GammaLinearWorkflow = (int)rhino_rendering_info.gamma_linear_workflow,
    PostEffects = (int)rhino_rendering_info.post_effects,
    RenderChannels = (int)rhino_rendering_info.render_channels,
    SafeFrame = (int)rhino_rendering_info.safe_frame,
    GroundPlane = (int)rhino_rendering_info.ground_plane,
    Skylight = (int)rhino_rendering_info.skylight,
    Sun = (int)rhino_rendering_info.sun,
}

public sealed record RenderSessionState(RenderStatus Status, bool Canceled, Guid Renderer, NodaTime.Duration Elapsed, bool Valuable, bool CanPause);

public closed record RenderingEvent {
    public sealed record SettingsChanged(RhinoDoc Document, RenderSetting Setting) : RenderingEvent;
    public sealed record RhinoSettingsChanged(RhinoDoc Document) : RenderingEvent;
    public sealed record Finished(Guid Session, Option<RhinoDoc> Document, bool Succeeded) : RenderingEvent;
    public sealed record EngineStateChanged(bool Busy) : RenderingEvent;
    public sealed record BakingCompleted : RenderingEvent;
    public sealed record PostEffectParameterChanged : RenderingEvent;
    public sealed record PostEffectSettingsChanged(RhinoDoc Document) : RenderingEvent;
    public sealed record TextureMappingsChanged(RhinoDoc Document, Guid Mapping) : RenderingEvent;
    public sealed record Cloned(Guid From, Guid To) : RenderingEvent;
    public sealed record ImageFileChanged(ImageFileEventArgs Change) : RenderingEvent;

    public static EventFamily<RenderingEvent> Events { get; } = new(nameof(RenderingEvent),
        static raised => raised switch {
            SettingsChanged { Document: var document } => Some(document.RuntimeSerialNumber),
            RhinoSettingsChanged { Document: var document } => Some(document.RuntimeSerialNumber),
            Finished { Document: var document } => document.Map(static held => held.RuntimeSerialNumber),
            PostEffectSettingsChanged { Document: var document } => Some(document.RuntimeSerialNumber),
            TextureMappingsChanged { Document: var document } => Some(document.RuntimeSerialNumber),
            EngineStateChanged or BakingCompleted or PostEffectParameterChanged or Cloned or ImageFileChanged => Option<uint>.None,
        },
        DocumentEvents.RenderSettingsChanged<RenderingEvent, SettingsChanged>(static (document, setting) => new SettingsChanged(document, (RenderSetting)setting)),
        EventRow.Of<RenderingEvent, RhinoSettingsChanged>(rhino_event_flags.rhino_settings_changed,
            static raised => raised.Document.Map(static document => new RhinoSettingsChanged(document))),
        EventRow.Of<RenderingEvent, RaisedEvent.OfRendering, Finished>(rhino_event_flags.rendering_finished,
            static raised => Some(new Finished(raised.Session, raised.Document, raised.Succeeded))),
        EventRow.Of<RenderingEvent, RaisedEvent.OfRendering, EngineStateChanged>(rhino_event_flags.render_engine_state_changed,
            static raised => Some(new EngineStateChanged(raised.Busy))),
        EventRow.Of<RenderingEvent, BakingCompleted>(rhino_event_flags.asynchronous_baking_completed, static _ => Some(new BakingCompleted())),
        EventRow.Of<RenderingEvent, PostEffectParameterChanged>(rhino_event_flags.post_effect_param_changed, static _ => Some(new PostEffectParameterChanged())),
        EventRow.Of<RenderingEvent, PostEffectSettingsChanged>(rhino_event_flags.post_effect_settings_changed,
            static raised => raised.Document.Map(static document => new PostEffectSettingsChanged(document))),
        EventRow.Of<RenderingEvent, RaisedEvent.OfId, TextureMappingsChanged>(rhino_event_flags.texture_mapping_table_changed,
            static raised => raised.Document.Map(document => new TextureMappingsChanged(document, raised.Id))),
        EventRow.Of<RenderingEvent, RaisedEvent.OfRendering, Cloned>(rhino_event_flags.render_window_cloned,
            static raised => Some(new Cloned(raised.Session, raised.Clone))) with {
            Fallback = Some(HostEvent.Of<RenderWindowClonedEventArgs>(static handler => RenderWindow.Cloned += handler, static handler => RenderWindow.Cloned -= handler)
                .Choose(static args => Some<RenderingEvent>(new Cloned(args.OldSessionId, args.NewSessionId)))),
        },
        EventRow.Of<RenderingEvent, ImageFileChanged>(
            (HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Saved += handler, static handler => ImageFile.Saved -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Loaded += handler, static handler => ImageFile.Loaded -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Deleted += handler, static handler => ImageFile.Deleted -= handler))
            .Choose(static args => Some(new ImageFileChanged(args)))));
}

public closed record RenderWindowEvent {
    public sealed record ChannelChanged : RenderWindowEvent;
    public sealed record SessionStateChanged : RenderWindowEvent;
    public sealed record PostEffectProgressed : RenderWindowEvent;
    public sealed record HistogramChanged : RenderWindowEvent;
    public sealed record PostEffectToggled : RenderWindowEvent;

    private static readonly Seq<EventRow<RenderWindowEvent>> s_events = [
        EventRow.Of<RenderWindowEvent, ChannelChanged>(rhino_event_flags.render_window_channel, static _ => Some(new ChannelChanged())),
        EventRow.Of<RenderWindowEvent, SessionStateChanged>(rhino_event_flags.render_window_session_state, static _ => Some(new SessionStateChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectProgressed>(rhino_event_flags.render_window_post_effect_progress, static _ => Some(new PostEffectProgressed())),
        EventRow.Of<RenderWindowEvent, HistogramChanged>(rhino_event_flags.render_window_histogram, static _ => Some(new HistogramChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectToggled>(rhino_event_flags.render_window_post_effect_on_off, static _ => Some(new PostEffectToggled())),
    ];

    internal static EventFamily<RenderWindowEvent> Of(Guid session, uint document)
        => new(nameof(RenderWindowEvent), _ => Conversions.Present(document), s_events) { Subject = Some(session) };
}

public sealed unsafe record RenderSession {
    private readonly uint _document;

    private RenderSession(Guid id, uint document, RenderFrame frame, Rectangle dataWindow) => (Id, _document, Frame, DataWindow) = (id, document, frame, dataWindow);

    public Guid Id { get; }
    public RenderFrame Frame { get; }
    public Rectangle DataWindow { get; init; }
    internal Option<CameraView> SourceCamera { get; init; }
    internal Func<CameraView, Fin<CameraView>> Placed { get; init; } = Fin.Succ;

    public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(_document));

    public EventFamily<RenderWindowEvent> Events => RenderWindowEvent.Of(Id, _document);

    public IO<CameraView> Camera
        => SourceCamera.Match(
            Some: camera => Frame.Size.Bind(size => IO.lift(camera.Sized(size))),
            None: () => NativeCamera).OnMainThread;

    public IO<CameraView> Reframe(CameraView camera) => Camera.Bind(actual => IO.lift(Reframe(camera, actual)));

    internal Fin<CameraView> Reframe(CameraView camera, CameraView actual) => Placed(camera.In(actual.Unit)).Bind(view => view.Sized(actual.Pixels));

    private IO<CameraView> NativeCamera
        => (from document in IO.lift(() => Document.ToFin(Fault.Of(RhinoReason.Missing, _document)))
            from viewport in use(static () => new ViewportInfo())
            from view in IO.lift(() => Native.Value<rhino_render_view>(Id, read => {
                read->viewport = (ON_Viewport*)Interop.NativeNonConstPointer(viewport);
                return HostNative.rhino_render_window_view_read(Id, read);
            }, viewport))
            from size in Frame.Size
            from camera in IO.lift(CameraSource.Viewed(viewport, size, document.ModelUnits,
                Some(new FocalBlur((ViewInfoFocalBlurModes)view.blur, view.blur_distance, view.blur_aperture, view.blur_jitter, view.blur_samples))))
            select camera).Bracket();

    public IO<RenderSessionState> State
        => Rows(new() { id = Id }).Bind(rows => IO.lift(rows.Head.ToFin(Fault.Of(RhinoReason.Missing, Id)).Bind(static row => Conversions.Known((RenderStatus)row.status).Map(status =>
            new RenderSessionState(status, row.canceled, row.renderer, NodaTime.Duration.FromSeconds(row.elapsed_seconds), row.valuable, row.can_pause)))));

    public IO<Unit> SetPaused(bool paused) => Command(paused ? rhino_render_session_command.pause : rhino_render_session_command.resume);

    public IO<Unit> Stop => Command(rhino_render_session_command.stop);

    public IO<Unit> Close => Command(rhino_render_session_command.close);

    public IO<Option<RenderSessionState>> Control(SessionControl control)
        => State.Bind(state => control switch {
            SessionControl.Pause when state.Status is RenderStatus.Paused => IO.pure(Some(state)),
            SessionControl.Pause when state.Status.Live && state.CanPause => Apply(SetPaused(paused: true)),
            SessionControl.Pause when state.Status.Live => IO.fail<Option<RenderSessionState>>(Fault.Of(RhinoReason.Unsupported, (Id, state.Status))),
            SessionControl.Resume when state.Status is RenderStatus.Paused => Apply(SetPaused(paused: false)),
            SessionControl.Resume when state.Status.Live => IO.pure(Some(state)),
            SessionControl.Pause or SessionControl.Resume => IO.fail<Option<RenderSessionState>>(Fault.Of(RhinoReason.Unavailable, (Id, state.Status))),
            SessionControl.Stop => state.Status.Live ? Apply(Stop) : IO.pure(Some(state)),
            SessionControl.Close => Close.Map(static _ => Option<RenderSessionState>.None),
        });

    private IO<Option<RenderSessionState>> Apply(IO<Unit> control) => control.Bind(_ => State.Map(Some));

    private IO<Unit> Command(rhino_render_session_command command) => IO.lift(() => Native.Value<Unit>(Id, _ => HostNative.rhino_render_session_control(Id, command))).OnMainThread;

    // --- [LOOKUP]

    public static IO<Option<RenderSession>> Find(Guid session) => Rows(new() { id = session }).Map(static rows => rows.Head.Bind(Opened)).OnMainThread;

    public static IO<Seq<RenderSession>> Of(Renderer renderer, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
        => Listed(renderer, document, includeQuiescent, includeInitializing).Map(static rows => rows.Choose(Opened).Strict()).OnMainThread;

    public static IO<Option<RenderSession>> Latest(Renderer renderer, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
        => Listed(renderer, document, includeQuiescent, includeInitializing).Bind(rows => End(rows, static row => row.newest, static row => row.oldest)).OnMainThread;

    public static IO<Option<RenderSession>> Oldest(Renderer renderer, Option<RhinoDoc> document = default, bool includeQuiescent = true, bool includeInitializing = true)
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
            .Map(window => new RenderSession(row.id, row.document, RenderFrame.Of(window), new Rectangle(System.Drawing.Point.Empty, window.Size())));

    private static IO<Seq<rhino_render_session>> Rows(rhino_render_session_request request)
        => (IO.lift(() => Native.Rows<rhino_render_session, rhino_render_session>(request.id, identity, rows => Called(request, rows)))
            | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<rhino_render_session>()))).As().OnMainThread;

    private static rhino_status Called(rhino_render_session_request request, rhino_rows* rows) => HostNative.rhino_render_sessions_read(&request, *rows);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderStatuses {
    extension(RenderStatus status) {
        public bool Live => status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused or RenderStatus.Waiting or RenderStatus.Quiescent;
    }
}
