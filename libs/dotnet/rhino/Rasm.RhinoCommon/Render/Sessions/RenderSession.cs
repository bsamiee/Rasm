using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderStatus {
    Quiescent = (int)rasm_rhino_render_session_status.quiescent,
    Initializing = (int)rasm_rhino_render_session_status.initializing,
    Rendering = (int)rasm_rhino_render_session_status.rendering,
    Paused = (int)rasm_rhino_render_session_status.paused,
    Completed = (int)rasm_rhino_render_session_status.completed,
    Canceled = (int)rasm_rhino_render_session_status.canceled,
    Aborted = (int)rasm_rhino_render_session_status.aborted,
    Failed = (int)rasm_rhino_render_session_status.failed,
    Reusing = (int)rasm_rhino_render_session_status.reusing,
    Disposed = (int)rasm_rhino_render_session_status.disposed,
    Deleted = (int)rasm_rhino_render_session_status.deleted,
    Waiting = (int)rasm_rhino_render_session_status.waiting,
}

public enum RenderSetting {
    Dithering = (int)rasm_rhino_rendering_info.dithering,
    CustomReflectiveEnvironment = (int)rasm_rhino_rendering_info.custom_reflective_environment,
    RhinoSettings = (int)rasm_rhino_rendering_info.rhino_settings,
    BackgroundEnvironment = (int)rasm_rhino_rendering_info.background_environment,
    CustomSkylightEnvironment = (int)rasm_rhino_rendering_info.custom_skylight_environment,
    GammaLinearWorkflow = (int)rasm_rhino_rendering_info.gamma_linear_workflow,
    PostEffects = (int)rasm_rhino_rendering_info.post_effects,
    RenderChannels,
    SafeFrame,
    GroundPlane,
    Skylight,
    Sun,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderSessionState(RenderStatus Status, bool Canceled, Guid Renderer, NodaTime.Duration Elapsed, bool Valuable);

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
        EventRow.Of<RenderingEvent, SettingsChanged>(rasm_rhino_event_kind.rendering_settings_changed,
            static raised => raised.Document.Map(document => new SettingsChanged(document, (RenderSetting)raised.Value))),
        EventRow.Of<RenderingEvent, RhinoSettingsChanged>(rasm_rhino_event_kind.rhino_settings_changed,
            static raised => raised.Document.Map(static document => new RhinoSettingsChanged(document))),
        EventRow.Of<RenderingEvent, Finished>(rasm_rhino_event_kind.rendering_finished, static raised => Some(new Finished(raised.Id, raised.Document, raised.Flag))),
        EventRow.Of<RenderingEvent, EngineStateChanged>(rasm_rhino_event_kind.render_engine_state_changed, static raised => Some(new EngineStateChanged(raised.Flag))),
        EventRow.Of<RenderingEvent, BakingCompleted>(rasm_rhino_event_kind.asynchronous_baking_completed, static _ => Some(new BakingCompleted())),
        EventRow.Of<RenderingEvent, PostEffectParameterChanged>(rasm_rhino_event_kind.post_effect_param_changed, static _ => Some(new PostEffectParameterChanged())),
        EventRow.Of<RenderingEvent, PostEffectSettingsChanged>(rasm_rhino_event_kind.post_effect_settings_changed,
            static raised => raised.Document.Map(static document => new PostEffectSettingsChanged(document))),
        EventRow.Of<RenderingEvent, TextureMappingsChanged>(rasm_rhino_event_kind.texture_mapping_table_changed,
            static raised => raised.Document.Map(document => new TextureMappingsChanged(document, raised.Id))),
        Changed(static handler => RenderChannels.Changed += handler, static handler => RenderChannels.Changed -= handler, RenderSetting.RenderChannels),
        Changed(static handler => SafeFrame.Changed += handler, static handler => SafeFrame.Changed -= handler, RenderSetting.SafeFrame),
        Changed(static handler => GroundPlane.Changed += handler, static handler => GroundPlane.Changed -= handler, RenderSetting.GroundPlane),
        Changed(static handler => Skylight.Changed += handler, static handler => Skylight.Changed -= handler, RenderSetting.Skylight),
        Changed(static handler => Sun.Changed += handler, static handler => Sun.Changed -= handler, RenderSetting.Sun),
        EventRow.Of<RenderingEvent, Cloned>(
            HostEvent.Of<RenderWindowClonedEventArgs>(static handler => RenderWindow.Cloned += handler, static handler => RenderWindow.Cloned -= handler)
                .Choose(static args => Some(new Cloned(args.OldSessionId, args.NewSessionId)))),
        EventRow.Of<RenderingEvent, ImageFileChanged>(
            (HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Saved += handler, static handler => ImageFile.Saved -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Loaded += handler, static handler => ImageFile.Loaded -= handler)
             + HostEvent.Of<ImageFileEventArgs>(static handler => ImageFile.Deleted += handler, static handler => ImageFile.Deleted -= handler))
            .Choose(static args => Some(new ImageFileChanged(args)))));

    private static EventRow<RenderingEvent> Changed(
        Action<EventHandler<RenderPropertyChangedEvent>> add, Action<EventHandler<RenderPropertyChangedEvent>> remove, RenderSetting setting,
        [CallerArgumentExpression(nameof(add))] string label = "")
        => EventRow.Of<RenderingEvent, SettingsChanged>(
            HostEvent.Of(add, remove, label).Choose(args => Optional(args.Document).Map(document => new SettingsChanged(document, setting))));
}

public closed record RenderWindowEvent {
    public sealed record ChannelChanged : RenderWindowEvent;

    public sealed record SessionStateChanged : RenderWindowEvent;

    public sealed record PostEffectProgressed : RenderWindowEvent;

    public sealed record HistogramChanged : RenderWindowEvent;

    public sealed record PostEffectToggled : RenderWindowEvent;

    public static EventFamily<RenderWindowEvent> Events { get; } = new(nameof(RenderWindowEvent), static _ => Option<uint>.None,
        EventRow.Of<RenderWindowEvent, ChannelChanged>(rasm_rhino_event_kind.render_window_channel, static _ => Some(new ChannelChanged())),
        EventRow.Of<RenderWindowEvent, SessionStateChanged>(rasm_rhino_event_kind.render_window_session_state, static _ => Some(new SessionStateChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectProgressed>(rasm_rhino_event_kind.render_window_post_effect_progress, static _ => Some(new PostEffectProgressed())),
        EventRow.Of<RenderWindowEvent, HistogramChanged>(rasm_rhino_event_kind.render_window_histogram, static _ => Some(new HistogramChanged())),
        EventRow.Of<RenderWindowEvent, PostEffectToggled>(rasm_rhino_event_kind.render_window_post_effect_on_off, static _ => Some(new PostEffectToggled())));
}

public sealed unsafe record RenderSession {
    private readonly uint _document;

    private RenderSession(Guid id, uint document, RenderFrame frame, Rectangle dataWindow) => (Id, _document, Frame, DataWindow) = (id, document, frame, dataWindow);

    public Guid Id { get; }

    public RenderFrame Frame { get; }

    public Rectangle DataWindow { get; init; }

    public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(_document));

    public EventFamily<RenderWindowEvent> Events => RenderWindowEvent.Events with { Document = _ => Conversions.Present(_document), Subject = Some(Id) };

    public IO<RenderSessionState> State
        => Row(new() { id = Id }).Map(static row => new RenderSessionState(
            (RenderStatus)row.status, row.canceled, row.renderer, NodaTime.Duration.FromSeconds(row.elapsed_seconds), row.valuable));

    public IO<Unit> Stop => Ended(static id => HostNative.rasm_rhino_render_session_stop(id));

    public IO<Unit> Close => Ended(static id => HostNative.rasm_rhino_render_session_close(id));

    // --- [READS]

    public static IO<Option<RenderSession>> Find(Guid session) => Read(new() { id = session });

    public static IO<Option<RenderSession>> Latest(Renderer renderer)
        => renderer.Id.Bind(static id => Read(new() {
            id = id, order = rasm_rhino_render_session_order.most_recent, by_renderer = true, quiescent = true, initializing = true,
        }));

    private static IO<Option<RenderSession>> Read(rasm_rhino_render_session_request request)
        => (Row(request).Map(static row => Some(row))
            | @catch(
                static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault
                    && fault.Reason.Exists(static reason => reason == RhinoReason.Declined || reason == RhinoReason.Missing),
                static _ => IO.pure(Option<rasm_rhino_render_session>.None)))
            .Bind(static found => IO.lift(() => found.Bind(static row => Optional(RenderWindow.FromSessionId(row.id))
                .Map(window => new RenderSession(row.id, row.document, RenderFrame.Of(window), new Rectangle(System.Drawing.Point.Empty, window.Size()))))));

    private static IO<rasm_rhino_render_session> Row(rasm_rhino_render_session_request request)
        => IO.lift(() => Native.Value<rasm_rhino_render_session>(request.id, session => Called(request, session))).OnMainThread;

    private static rasm_rhino_status Called(rasm_rhino_render_session_request request, rasm_rhino_render_session* session)
        => HostNative.rasm_rhino_render_session_read(&request, session);

    // --- [ENDINGS]

    private IO<Unit> Ended(Func<Guid, rasm_rhino_status> call) => IO.lift(() => Native.Value<byte>(Id, _ => call(Id))).Map(static _ => unit).OnMainThread;
}
