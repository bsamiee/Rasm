using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using NodaTime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class RealtimeHost(Func<rhino_realtime_event, Fin<rhino_status>> raised) {
    private readonly Func<rhino_realtime_event, Fin<rhino_status>> _raised = raised;

    internal static IO<rhino_handle> Register(RealtimeDefinition definition, Guid id, Func<rhino_realtime_event, Fin<rhino_status>> raised)
        => Native.Register(id, new RealtimeHost(raised), (session, context, handle) => Native.Sent(LocalText.Of(definition.Product).Local, name => {
            rhino_realtime_mode mode = new() {
                id = id,
                name = name,
                hud = definition.Hud.Fold(rhino_realtime_hud_flags.none, static (flags, part) => flags | part.Flag),
                fast_draw = definition.FastDraw,
                capture_progress = definition.CaptureProgress,
            };
            return HostNative.rhino_realtime_mode_register(session, &mode, new() { on = &Raised, released = &Native.Released, context = context }, handle);
        }));

    internal static IO<Unit> State(rhino_handle mode, uint instance, RealtimeSession session)
        => Native.Call<byte>(instance, (native, _) => Native.Sent(Conversions.Unset(session.Status), status => {
            rhino_realtime_state state = new() {
                status = status,
                progress = session.Progress.IfNone(0d),
                pass = session.Pass,
                maximum_passes = Conversions.Unset(session.Limit),
                started = true,
                completed = session.Completed,
                frame_available = session.Locked || session.Frame.IsSome,
                paused = session.PausedAt.IsSome,
                locked = session.Locked,
                post_effects = session.Effects,
            };
            return HostNative.rhino_realtime_state_set(native, mode, instance, &state);
        })).Map(static _ => unit);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_realtime_event* raised) => Native.Dispatch<RealtimeHost>(context, host => host._raised(*raised));
}

public abstract class RealtimeEngine<TSelf> : RealtimeDisplayMode where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new() {

    // --- [STATE]

    internal static readonly Atom<HashMap<Guid, TSelf>> s_running = Atom(HashMap<Guid, TSelf>());

    internal static readonly Ref<(Option<rhino_handle> Mode, HashMap<uint, (TSelf Engine, Option<Seq<(Mesh Mesh, Material Material)>> Batch)> Instances)> s_native =
        Ref((Option<rhino_handle>.None, HashMap<uint, (TSelf, Option<Seq<(Mesh, Material)>>)>()));

    private readonly Ref<Option<Owned<RealtimeRun>>> _runs = Ref(Option<Owned<RealtimeRun>>.None);
    private readonly Atom<Option<DisplayPipelineAttributes>> _attributes = Atom(Option<DisplayPipelineAttributes>.None);

    private sealed record RealtimeRun(Atom<RealtimeSession> Session, RealtimeWork Work, Guid Viewport, Option<(rhino_handle Mode, uint Instance)> Native);

    // --- [ROWS]

    protected abstract IO<RealtimeWork> Start(RealtimeStart start);

    protected Option<RealtimeSession> Running => _runs.Value.Map(static owned => owned.Value.Session.Value);

    // --- [LIFECYCLE]

    public sealed override void PostConstruct() => SetUseDrawOpenGl(TSelf.Definition.OpenGl);

    public sealed override bool DrawOpenGl() => TSelf.Definition.OpenGl;

    public sealed override bool UseFastDraw() => TSelf.Definition.FastDraw;

    public sealed override void CreateWorld(RhinoDoc doc, ViewInfo viewInfo, DisplayPipelineAttributes displayPipelineAttributes) => _attributes.Swap(_ => Some(displayPipelineAttributes));

    public sealed override bool StartRenderer(int w, int h, RhinoDoc doc, ViewInfo view, ViewportInfo viewportInfo, bool forCapture, RenderWindow renderWindow)
        => Session.Run(Started(new RealtimeTarget(new Size(w, h), forCapture, renderWindow), doc, IO.pure((View: view, Viewport: viewportInfo, Attributes: _attributes.Value)),
            None, Conversions.Present(MaxPasses > 0, MaxPasses)
                | _attributes.Value.Bind(static attributes => Conversions.Present(attributes.RealtimeRenderPasses > 0, attributes.RealtimeRenderPasses)))).IsSucc;

    public sealed override bool OnRenderSizeChanged(int width, int height)
        => Session.Run(Resized(new Size(width, height)).Bind(handled => handled ? IO.pure(value: true) : IO.lift(() => base.OnRenderSizeChanged(width, height))))
            .IfFail(alternative: false);

    public sealed override void ShutdownRenderer() => ignore(Session.Run(Stopped));

    public sealed override void GetRenderSize(out int width, out int height) => (width, height) = Running.Map(static session => (session.Target.Size.Width, session.Target.Size.Height)).IfNone((0, 0));

    internal IO<Unit> Started(
        RealtimeTarget target, RhinoDoc doc, IO<(ViewInfo View, ViewportInfo Viewport, Option<DisplayPipelineAttributes> Attributes)> camera,
        Option<(rhino_handle Mode, uint Instance)> native, Option<int> limit)
        => (from run in Scopes.Replace(_runs,
                from held in camera
                from sized in IO.lift(() => target.Window.SetSize(target.Size))
                from channels in ChannelPlan.Applied(RenderFrame.Of(target.Window), TSelf.Definition.Channels, None, hostWires: false)
                from now in IO.lift(TSelf.Definition.Clock.GetCurrentInstant)
                from feed in SceneFeed.Of(new FeedSource.Document(doc, held.View, held.Attributes), TSelf.Definition.Feed with { NotifyChanges = !target.ForCapture },
                    Some(IO.lift(() => _runs.Value.Bind(static owned => owned.Value.Work.Wake)).Bind(static wake => wake.IfNone(unitIO))))
                from world in feed.World
                from work in Start(new RealtimeStart(target, doc, held.View, held.Viewport, feed) { Channels = channels })
                let run = new RealtimeRun(Atom(new RealtimeSession(target, now, Pass: 0, limit)), work, held.Viewport.Id, native)
                from attached in unless(native.IsSome, Attached(run) | @catch(error => work.Stop.Bind(_ => IO.fail<Unit>(error)))).As()
                select run).Scoped()
            from registered in unless(target.ForCapture, s_running.SwapIO(held => held.AddOrUpdate(run.Viewport, (TSelf)this)).Map(unit)).As()
            select unit)
        .Catch(error => Closed.Bind(_ => IO.fail<Unit>(error))).As();

    private IO<Unit> Attached(RealtimeRun run)
        => from hud in (
                from control in toSeq(HudControl.Items)
                from gesture in toSeq(HudGesture.Items)
                where (control.Act.IsSome && gesture == HudGesture.Left) || run.Work.Hud.IsSome
                select (Control: control, Gesture: gesture))
            .MapM(row => row.Gesture.Of(row.Control)(this).Within(_ => Clicked(row.Control, row.Gesture)))
           from passes in HostEvent.Of<HudMaxPassesChangedEventArgs>(handler => MaxPassesChanged += handler, handler => MaxPassesChanged -= handler)
               .Within(args => Edited(args.MaxPasses))
           from settings in run.Work.Settings.Traverse(react => HostEvent.Of<DisplayPipelineSettingsChangedEventArgs>(
                   handler => OnDisplayPipelineSettingsChanged += handler, handler => OnDisplayPipelineSettingsChanged -= handler)
               .Within(args => react(args.Attributes))).As()
           from framebuffer in run.Work.Framebuffer.Traverse(draw => HostEvent.Of<InitFramebufferEventArgs>(
                   handler => OnInitFramebuffer += handler, handler => OnInitFramebuffer -= handler)
               .Within(args => draw(args.Pipeline))).As()
           from middleground in run.Work.Middleground.Traverse(draw => HostEvent.Of<DrawMiddlegroundEventArgs>(
                   handler => OnDrawMiddleground += handler, handler => OnDrawMiddleground -= handler)
               .Within(args => draw(args.Pipeline))).As()
           select unit;

    internal IO<bool> Resized(Size size)
        => _runs.Value.Bind(owned => owned.Value.Work.Resize.Map(resize => (Resize: resize, Target: owned.Value.Session.Value.Target with { Size = size }))).Match(
            Some: held =>
                from sized in IO.lift(() => held.Target.Window.SetSize(size))
                from restarted in Changed((session, now) => (session with { Target = held.Target }).Restarted(now), None)
                from resized in held.Resize(held.Target)
                select true,
            None: static () => IO.pure(value: false));

    internal IO<Unit> Stopped => _runs.Value.Traverse(static owned => owned.Value.Work.Stop).As().Map(static _ => unit).Ensuring(Closed);

    private IO<Unit> Closed
        => from removed in s_running.SwapIO(held => _runs.Value
               .Map(static owned => owned.Value.Viewport)
               .Filter(viewport => held.Find(viewport).Exists(running => ReferenceEquals(running, this)))
               .Map(held.Remove)
               .IfNone(held))
           from cleared in Scopes.Clear(_runs)
           select unit;

    internal IO<Unit> Hooked<T>(Func<RealtimeWork, Option<Func<T, IO<Unit>>>> hook, T value)
        => _runs.Value.Bind(owned => hook(owned.Value.Work)).Traverse(react => react(value)).As().Map(static _ => unit);

    // --- [FRAMES]

    public sealed override bool IsRendererStarted() => Running.IsSome;

    public sealed override bool IsFrameBufferAvailable(ViewInfo view)
        => Running.Exists(session => session.Locked || session.Frame.Exists(frame => session.Target.ForCapture || frame == ComputeViewportCrc(view)));

    public sealed override bool IsCompleted() => Running.Exists(static session => session.Completed);

    public sealed override int LastRenderedPass() => Running.Map(static session => session.Pass).IfNone(base.LastRenderedPass);

    public sealed override bool ShowCaptureProgress() => TSelf.Definition.CaptureProgress;

    public sealed override double CaptureProgress() => Running.Bind(static session => session.Progress).IfNone(base.CaptureProgress);

    // --- [HUD]

    public sealed override bool HudShow() => Shows(HudPart.Shown);

    public sealed override bool HudShowControls() => Shows(HudPart.Controls);

    public sealed override string HudProductName() => LocalText.Of(TSelf.Definition.Product).Local;

    public sealed override string HudCustomStatusText() => Conversions.Unset(Running.Bind(static session => session.Status));

    public sealed override bool HudShowCustomStatusText() => Shows(HudPart.StatusText);

    public sealed override int HudLastRenderedPass() => Running.Map(static session => session.Pass).IfNone(base.HudLastRenderedPass);

    public sealed override bool HudShowPasses() => Shows(HudPart.Passes);

    public sealed override int HudMaximumPasses() => Running.Bind(static session => session.Limit).IfNone(base.HudMaximumPasses);

    public sealed override bool HudShowMaxPasses() => Shows(HudPart.MaximumPasses);

    public sealed override bool HudAllowEditMaxPasses() => Shows(HudPart.MaximumPassesEdit);

    public sealed override bool HudRendererPaused() => Running.Exists(static session => session.PausedAt.IsSome);

    public sealed override bool HudRendererLocked() => Running.Exists(static session => session.Locked);

    public sealed override DateTime HudStartTime() => Running.Map(static session => session.Started.ToDateTimeUtc()).IfNone(base.HudStartTime);

    private bool Shows(HudPart part) => TSelf.Definition.Hud.Contains(part) && part.Visible(Running);

    internal IO<Unit> Clicked(HudControl control, HudGesture gesture)
        => control.Act.Filter(_ => gesture == HudGesture.Left).Traverse(act => Changed((session, now) => session.With(act, now), None)).As()
            .Bind(_ => Hooked(static work => work.Hud, new HudEvent.Clicked(control, gesture)));

    internal IO<Unit> Edited(int maxPasses)
        => Changed((session, now) => session.With(new RealtimeControl.Limit(Some(maxPasses)), now), None)
            .Bind(_ => Hooked(static work => work.Hud, new HudEvent.MaxPassesEdited(maxPasses)));

    // --- [REPORTS]

    public IO<Unit> Control(RealtimeControl control) => Changed((session, now) => session.With(control, now), Some(control));

    protected IO<Unit> Report(RealtimeReport report)
        => report switch {
            RealtimeReport.Pass { Number: var pass, View: var view } => IO.lift(() => ComputeViewportCrc(view))
                .Bind(frame => Changed((session, _) => session.Locked ? session : session with { Pass = pass, Frame = Some(frame) }, None)),
            RealtimeReport.Converged => Changed(static (session, _) => session.Locked ? session : session with { Converged = true }, None),
            RealtimeReport.Reset => Changed(static (session, now) => session.Locked ? session : session.Restarted(now), None),
            RealtimeReport.Status { Text: var text } => Changed((session, _) => session with { Status = text }, None),
        };

    private IO<Unit> Changed(Func<RealtimeSession, Instant, RealtimeSession> change, Option<RealtimeControl> control)
        => from now in IO.lift(TSelf.Definition.Clock.GetCurrentInstant)
           from shown in _runs.Value.Traverse(owned => IO.lift(() => owned.Value.Session.Swap(session => change(session, now)))
               .Bind(session => Shown(owned.Value, session, control))).As()
           select unit;

    private IO<Unit> Shown(RealtimeRun run, RealtimeSession session, Option<RealtimeControl> control)
        => run.Native.Match(
            Some: native => RealtimeHost.State(native.Mode, native.Instance, session),
            None: () => control.Traverse(Applied).As().Bind(_ => IO.lift(SignalRedraw)));

    private IO<Unit> Applied(RealtimeControl control)
        => IO.lift(() => control switch {
            RealtimeControl.Pause { Paused: var paused } => ignore(Paused = paused),
            RealtimeControl.Lock { Locked: var locked } => ignore(Locked = locked),
            RealtimeControl.Effects { Shown: var shown } => ignore(PostEffectsOn = shown),
            RealtimeControl.Limit { Passes: var passes } => ignore(MaxPasses = Conversions.Unset(passes)),
        });
}

public sealed class RealtimeEngineInfo<TEngine> : RealtimeDisplayModeClassInfo where TEngine : RealtimeEngine<TEngine>, IDefined<RealtimeDefinition>, new() {
    public override string Name => LocalText.Of(TEngine.Definition.Product).Local;
    public override Guid GUID => typeof(TEngine).GUID;
    public override bool DrawOpenGl => TEngine.Definition.OpenGl;
    public override DisplayTechnology RequiredDisplayTechnology => TEngine.Definition.Technology;
    public override Type RealtimeDisplayModeType => typeof(TEngine);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class RealtimeEngine {

    // --- [REGISTRATION]

    public static IO<Unit> Register<TSelf>() where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => (Native.Available && TSelf.Definition.DynamicMeshes
            ? RealtimeHost.Register(TSelf.Definition, typeof(TSelf).GUID, Dispatched<TSelf>).Bind(static mode =>
                Scopes.Acquired(
                        RealtimeEngine<TSelf>.s_native.Exchange(state => (Some(mode), state.Instances)),
                        static _ => RealtimeEngine<TSelf>.s_native.Exchange(static _ => (None, []))
                            .Bind(static prior => Calls.Each(toSeq(prior.Instances.Values).Map(static held =>
                                held.Batch.Traverse(Disposed).As().Ensuring(held.Engine.Stopped))).Map(unit)))
                    .Map(unit))
            : IO.lift(Session.PlugIn).Bind(static plugIn => Registrations.Register(plugIn, typeof(TSelf).Assembly, [Registrations.DisplayMode<RealtimeEngineInfo<TSelf>>()]))).Scoped();

    public static IO<Option<TSelf>> In<TSelf>(RhinoDoc doc, ViewportTarget viewport) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => Viewports.With(doc, viewport, static row => IO.lift(() => RealtimeEngine<TSelf>.s_running.Value.Find(row.Viewport.Id)));

    // --- [NATIVE]

    private static Fin<rhino_status> Dispatched<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => Session.Run(Raised<TSelf>(raised)).Map(static _ => rhino_status.done);

    private static IO<Unit> Raised<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => from kind in IO.lift(Conversions.Known(raised.kind))
           from instance in kind is rhino_realtime_event_kind.dynamic_mesh
               ? IO.pure(Option<TSelf>.None)
               : RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, kind switch {
                   rhino_realtime_event_kind.start or rhino_realtime_event_kind.stop => state.Instances.Remove(raised.instance),
                   rhino_realtime_event_kind.dynamic_meshes => state.Instances.TrySetItem(raised.instance, static held => (held.Engine, Some(Seq<(Mesh, Material)>()))),
                   rhino_realtime_event_kind.resize or rhino_realtime_event_kind.dynamic_mesh or rhino_realtime_event_kind.settings or rhino_realtime_event_kind.frame_buffer
                       or rhino_realtime_event_kind.before_objects or rhino_realtime_event_kind.after_objects or rhino_realtime_event_kind.status_bar
                       or rhino_realtime_event_kind.maximum_passes or rhino_realtime_event_kind.paused or rhino_realtime_event_kind.locked or rhino_realtime_event_kind.post_effects
                       => state.Instances.TrySetItem(raised.instance, static held => (held.Engine, None)),
               })).Bind(prior => prior.Instances.Find(raised.instance)
                   .Traverse(held => Flushed(held, kind is rhino_realtime_event_kind.start or rhino_realtime_event_kind.stop)).As()).Uninterrupted
           let running = IO.lift(Conversions.Required(instance, subject: raised.instance))
           from handled in kind switch {
               rhino_realtime_event_kind.start => Opened<TSelf>(raised),
               rhino_realtime_event_kind.stop => running.Map(unit),
               rhino_realtime_event_kind.dynamic_meshes => unitIO,
               rhino_realtime_event_kind.dynamic_mesh => Copied<TSelf>(raised),
               rhino_realtime_event_kind.resize => running.Bind(engine => engine.Resized(new Size(raised.width, raised.height)).Map(unit)),
               rhino_realtime_event_kind.settings => running.Bind(engine => DisplayModes.With(raised.mode, mode => engine.Hooked(static work => work.Settings, mode.DisplayAttributes))),
               rhino_realtime_event_kind.frame_buffer => running.Bind(engine => engine.Hooked(static work => work.Framebuffer, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.before_objects => running.Bind(engine => engine.Hooked(static work => work.BeforeObjects, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.after_objects => running.Bind(engine => engine.Hooked(static work => work.AfterObjects, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.status_bar => running.Bind(engine => (
                   from control in toSeq(HudControl.Items).Find(control => control.Component == raised.component)
                   from gesture in toSeq(HudGesture.Items).Find(gesture => gesture.Click == raised.click)
                   select engine.Clicked(control, gesture)).IfNone(unitIO)),
               rhino_realtime_event_kind.maximum_passes => running.Bind(engine => engine.Edited(raised.maximum_passes)),
               rhino_realtime_event_kind.paused => running.Bind(engine => engine.Control(new RealtimeControl.Pause(raised.enabled))),
               rhino_realtime_event_kind.locked => running.Bind(engine => engine.Control(new RealtimeControl.Lock(raised.enabled))),
               rhino_realtime_event_kind.post_effects => running.Bind(engine => engine.Control(new RealtimeControl.Effects(raised.enabled))),
           }
           select unit;

    private static IO<Unit> Opened<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => from doc in IO.lift(Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(raised.document), subject: raised.document))
           from mode in IO.lift(Conversions.Required(RealtimeEngine<TSelf>.s_native.Value.Mode, subject: typeof(TSelf)))
           from window in IO.lift(Conversions.Required(RenderWindow.FromSessionId(raised.session), subject: raised.session))
           let engine = new TSelf()
           from started in engine.Started(
               new RealtimeTarget(new Size(raised.width, raised.height), raised.for_capture, window),
               doc,
               Camera(raised),
               Some((mode, raised.instance)),
               Conversions.Present(raised.maximum_passes > 0, raised.maximum_passes))
           from added in RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.Add(raised.instance, (engine, None)))).Map(unit)
               | @catch(error => IO.fail<Unit>(error).Ensuring(engine.Stopped))
           select unit;

    private static IO<(ViewInfo View, ViewportInfo Viewport, Option<DisplayPipelineAttributes> Attributes)> Camera(rhino_realtime_event raised)
        => from view in use(static () => new ViewInfo())
           from viewport in use(static () => new ViewportInfo())
           from camera in IO.lift(() => Native.Value<rhino_realtime_camera>(raised.instance, read => {
               read->view = (void*)Interop.NativeNonConstPointer(view.Viewport);
               read->viewport = (void*)Interop.NativeNonConstPointer(viewport);
               return HostNative.rhino_realtime_camera_read(raised.view, raised.viewport, read);
           }, view, viewport))
           from focused in IO.lift(() => ignore((view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
               = ((ViewInfoFocalBlurModes)camera.blur, camera.blur_distance, camera.blur_aperture, camera.blur_jitter, camera.blur_samples)))
           from description in Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(raised.mode)))
           select (View: view, Viewport: viewport, Attributes: description.Map(static held => held.DisplayAttributes));

    private static IO<Unit> Copied<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => (from mesh in use(static () => new Mesh())
            from copied in IO.lift(() => Native.Value<byte>(raised.instance,
                _ => HostNative.rhino_realtime_mesh_read(raised.mesh, (void*)Interop.NativeGeometryNonConstPointer(mesh)), mesh))
            from material in Scopes.Acquired(IO.lift(() => Native.Rows<rhino_archive, Fin<Material>>(
                    raised.instance, static archive => Native.Unarchived<Material>(archive),
                    archive => HostNative.rhino_realtime_material_read(raised.material, *archive))
                .Bind(static archived => archived.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(Material))))
                .Bind(static held => held)))
            from stored in RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.SetItem(raised.instance,
                held => (held.Engine, Some(held.Batch.IfNone(Seq<(Mesh, Material)>()).Add((mesh, material)))))))
            select unit).BracketFail().Uninterrupted;

    private static IO<TSelf> Flushed<TSelf>((TSelf Engine, Option<Seq<(Mesh Mesh, Material Material)>> Batch) held, bool stopping)
        where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => held.Batch.Traverse(batch => IO.pure(batch).Using(rows => held.Engine.Hooked(static work => work.DynamicMeshes, rows), Disposed)).As()
            .Ensuring(stopping ? held.Engine.Stopped : unitIO)
            .Map(_ => held.Engine);

    private static IO<Unit> Disposed(Seq<(Mesh Mesh, Material Material)> batch) => Calls.Each(batch.Bind(static row => Seq(IO.lift(row.Mesh.Dispose), IO.lift(row.Material.Dispose)))).Map(unit);
}
