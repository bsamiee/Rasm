using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Sessions;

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

// --- [MODELS] --------------------------------------------------------------------------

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
        EventRow.Of<RenderingEvent, SettingsChanged>(rhino_event_kind.rendering_settings_changed,
            static raised => raised.Document.Map(document => new SettingsChanged(document, (RenderSetting)raised.Value))) with {
            Fallback = Some(
                Changed(static handler => RenderChannels.Changed += handler, static handler => RenderChannels.Changed -= handler, RenderSetting.RenderChannels)
                + Changed(static handler => SafeFrame.Changed += handler, static handler => SafeFrame.Changed -= handler, RenderSetting.SafeFrame)
                + Changed(static handler => GroundPlane.Changed += handler, static handler => GroundPlane.Changed -= handler, RenderSetting.GroundPlane)
                + Changed(static handler => Skylight.Changed += handler, static handler => Skylight.Changed -= handler, RenderSetting.Skylight)
                + Changed(static handler => Sun.Changed += handler, static handler => Sun.Changed -= handler, RenderSetting.Sun)),
        },
        EventRow.Of<RenderingEvent, RhinoSettingsChanged>(rhino_event_kind.rhino_settings_changed,
            static raised => raised.Document.Map(static document => new RhinoSettingsChanged(document))),
        EventRow.Of<RenderingEvent, Finished>(rhino_event_kind.rendering_finished, static raised => Some(new Finished(raised.Id, raised.Document, raised.Flag))),
        EventRow.Of<RenderingEvent, EngineStateChanged>(rhino_event_kind.render_engine_state_changed, static raised => Some(new EngineStateChanged(raised.Flag))),
        EventRow.Of<RenderingEvent, BakingCompleted>(rhino_event_kind.asynchronous_baking_completed, static _ => Some(new BakingCompleted())),
        EventRow.Of<RenderingEvent, PostEffectParameterChanged>(rhino_event_kind.post_effect_param_changed, static _ => Some(new PostEffectParameterChanged())),
        EventRow.Of<RenderingEvent, PostEffectSettingsChanged>(rhino_event_kind.post_effect_settings_changed,
            static raised => raised.Document.Map(static document => new PostEffectSettingsChanged(document))),
        EventRow.Of<RenderingEvent, TextureMappingsChanged>(rhino_event_kind.texture_mapping_table_changed,
            static raised => raised.Document.Map(document => new TextureMappingsChanged(document, raised.Id))),
        EventRow.Of<RenderingEvent, Cloned>(rhino_event_kind.render_window_cloned,
            static raised => raised.Ids.Head.Map(clone => new Cloned(raised.Id, clone))) with {
            Fallback = Some(HostEvent.Of<RenderWindowClonedEventArgs>(static handler => RenderWindow.Cloned += handler, static handler => RenderWindow.Cloned -= handler)
                .Choose(static args => Some<RenderingEvent>(new Cloned(args.OldSessionId, args.NewSessionId)))),
        },
        EventRow.Of<RenderingEvent, ImageFileChanged>(
            (HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Saved += handler, static handler => ImageFile.Saved -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Loaded += handler, static handler => ImageFile.Loaded -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Deleted += handler, static handler => ImageFile.Deleted -= handler))
            .Choose(static args => Some(new ImageFileChanged(args)))));

    private static HostEvent<RenderingEvent> Changed(
        Action<EventHandler<RenderPropertyChangedEvent>> add, Action<EventHandler<RenderPropertyChangedEvent>> remove, RenderSetting setting,
        [CallerArgumentExpression(nameof(add))] string label = "")
        => HostEvent.Of(add, remove, label).Choose(args => Optional(args.Document).Map<RenderingEvent>(document => new SettingsChanged(document, setting)));
}

public closed record RenderWindowEvent {
    public sealed record ChannelChanged : RenderWindowEvent;

    public sealed record SessionStateChanged : RenderWindowEvent;

    public sealed record PostEffectProgressed : RenderWindowEvent;

    public sealed record HistogramChanged : RenderWindowEvent;

    public sealed record PostEffectToggled : RenderWindowEvent;

    private static readonly Seq<EventRow<RenderWindowEvent>> s_events = [
        EventRow.Of<RenderWindowEvent, ChannelChanged>(rhino_event_kind.render_window_channel, static _ => Some(new ChannelChanged())),
        EventRow.Of<RenderWindowEvent, SessionStateChanged>(rhino_event_kind.render_window_session_state, static _ => Some(new SessionStateChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectProgressed>(rhino_event_kind.render_window_post_effect_progress, static _ => Some(new PostEffectProgressed())),
        EventRow.Of<RenderWindowEvent, HistogramChanged>(rhino_event_kind.render_window_histogram, static _ => Some(new HistogramChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectToggled>(rhino_event_kind.render_window_post_effect_on_off, static _ => Some(new PostEffectToggled())),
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

    public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(_document));

    public EventFamily<RenderWindowEvent> Events => RenderWindowEvent.Of(Id, _document);

    public IO<CameraView> Camera
        => SourceCamera.Match(
            Some: camera => Frame.Size.Bind(size => IO.lift(camera.Pixels == size ? camera : camera.Sized(size))),
            None: () => NativeCamera).OnMainThread;

    private IO<CameraView> NativeCamera
        => (from document in IO.lift(() => Document.ToFin(Fault.Of(RhinoReason.Missing, _document)))
            from viewport in use(static () => new ViewportInfo())
            from view in IO.lift(() => Native.Value<rhino_render_view>(Id, read => {
                read->viewport = (void*)Interop.NativeNonConstPointer(viewport);
                return HostNative.rhino_render_window_view_read(Id, read);
            }, viewport))
            from size in Frame.Size
            from camera in IO.lift(CameraSource.Viewed(viewport, size, document.ModelUnits,
                Some(new FocalBlur((ViewInfoFocalBlurModes)view.blur, view.blur_distance, view.blur_aperture, view.blur_jitter, view.blur_samples))))
            select camera).Bracket();

    public IO<RenderSessionState> State
        => Row(new() { id = Id }).Map(static row => new RenderSessionState(
            (RenderStatus)row.status, row.canceled, row.renderer, NodaTime.Duration.FromSeconds(row.elapsed_seconds), row.valuable, row.can_pause));

    public IO<Unit> SetPaused(bool paused) => Control(id => HostNative.rhino_render_session_pause(id, paused));

    public IO<Unit> Stop => Control(static id => HostNative.rhino_render_session_stop(id));

    public IO<Unit> Close => Control(static id => HostNative.rhino_render_session_close(id));

    // --- [READS]

    public static IO<Option<RenderSession>> Find(Guid session) => Read(new() { id = session });

    public static IO<Option<RenderSession>> Latest(Renderer renderer, Option<RhinoDoc> document = default)
        => renderer.Id.Bind(id => Read(new() {
            id = id, order = rhino_render_session_order.most_recent, by_renderer = true, quiescent = true, initializing = true,
        }, document));

    private static IO<Option<RenderSession>> Read(rhino_render_session_request request, Option<RhinoDoc> document = default)
        => (Row(request).Map(static row => Some(row))
            | @catch(
                static error => error.Only(RhinoReason.Declined, RhinoReason.Missing),
                static _ => IO.pure(Option<rhino_render_session>.None)))
            .Bind(found => IO.lift(() => found.Filter(row => document.ForAll(doc => doc.RuntimeSerialNumber == row.document))
                .Bind(static row => Optional(RenderWindow.FromSessionId(row.id))
                    .Map(window => new RenderSession(row.id, row.document, RenderFrame.Of(window), new Rectangle(System.Drawing.Point.Empty, window.Size())))))).OnMainThread;

    private static IO<rhino_render_session> Row(rhino_render_session_request request)
        => IO.lift(() => Native.Value<rhino_render_session>(request.id, session => Called(request, session))).OnMainThread;

    private static rhino_status Called(rhino_render_session_request request, rhino_render_session* session) => HostNative.rhino_render_session_read(&request, session);

    // --- [PLAYBACK]

    private IO<Unit> Control(Func<Guid, rhino_status> call) => IO.lift(() => Native.Value<byte>(Id, _ => call(Id)).Map(static _ => unit)).OnMainThread;
}
