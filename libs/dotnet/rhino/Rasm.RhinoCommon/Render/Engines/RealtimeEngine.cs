using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using NodaTime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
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

file sealed class EngineAssembly(Type info) : Assembly {
    public override Type[] GetExportedTypes() => [info];
}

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

    internal static readonly Ref<(Option<rhino_handle> Mode, HashMap<uint, (RealtimeEngine<TSelf> Engine, Option<Seq<DynamicMesh>> Batch)> Instances)> s_native =
        Ref((Mode: Option<rhino_handle>.None, Instances: HashMap<uint, (RealtimeEngine<TSelf> Engine, Option<Seq<DynamicMesh>> Batch)>()));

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

    public sealed override void CreateWorld(RhinoDoc doc, ViewInfo viewInfo, DisplayPipelineAttributes displayPipelineAttributes)
        => _attributes.Swap(_ => Some(displayPipelineAttributes));

    public sealed override bool StartRenderer(int w, int h, RhinoDoc doc, ViewInfo view, ViewportInfo viewportInfo, bool forCapture, RenderWindow renderWindow)
        => Session.Run(Started(new RealtimeTarget(new Size(w, h), forCapture, renderWindow), doc, view, viewportInfo, _attributes.Value, None)).IsSucc;

    public sealed override bool OnRenderSizeChanged(int width, int height)
        => Session.Run(Resized(new Size(width, height)).Bind(handled => handled ? IO.pure(value: true) : IO.lift(() => base.OnRenderSizeChanged(width, height))))
            .IfFail(alternative: false);

    public sealed override void ShutdownRenderer() => ignore(Session.Run(Stopped));

    public sealed override void GetRenderSize(out int width, out int height)
        => (width, height) = Running.Map(static session => (session.Target.Size.Width, session.Target.Size.Height)).IfNone((0, 0));

    internal IO<Unit> Started(
        RealtimeTarget target, RhinoDoc doc, ViewInfo view, ViewportInfo viewport, Option<DisplayPipelineAttributes> attributes,
        Option<(rhino_handle Mode, uint Instance)> native, Option<int> capturePasses = default)
        => (from run in Scopes.Replace(_runs,
                from sized in IO.lift(() => target.Window.SetSize(target.Size))
                from added in EnginePipeline.Requested(RenderFrame.Of(target.Window), [], None)
                from now in IO.lift(TSelf.Definition.Clock.GetCurrentInstant)
                let limit = target.ForCapture
                    ? native.IsSome ? capturePasses : MaxPasses is > 0 and var passes ? Some(passes) : Option<int>.None
                    : Option<int>.None
                from feed in SceneFeed.Of(new FeedSource.Document(doc, view, attributes), TSelf.Definition.Feed with { NotifyChanges = !target.ForCapture },
                    Some(IO.lift(() => _runs.Value.Bind(static owned => owned.Value.Work.Wake)).Bind(static wake => wake.IfNone(unitIO))))
                from world in feed.World
                from work in Start(new RealtimeStart(target, doc, view, viewport, feed))
                let run = new RealtimeRun(Atom(new RealtimeSession(target, now, Pass: 0, limit)), work, viewport.Id, native)
                from attached in unless(native.IsSome, Attached(run) | @catch(error => work.Stop.Bind(_ => IO.fail<Unit>(error)))).As()
                select run).Scoped()
            from registered in s_running.SwapIO(held => held.AddOrUpdate(run.Viewport, (TSelf)this))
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
        => from removed in s_running.SwapIO(held => _runs.Value.Map(owned => held.Remove(owned.Value.Viewport)).IfNone(held))
           from cleared in Scopes.Clear(_runs).Scoped()
           select unit;

    internal IO<Unit> Meshed(Seq<DynamicMesh> batch)
        => _runs.Value.Bind(static owned => owned.Value.Work.DynamicMeshes).Traverse(deliver => deliver(batch)).As().Map(static _ => unit);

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
            .Bind(_ => Delivered(new HudEvent.Clicked(control, gesture)));

    internal IO<Unit> Edited(int maxPasses)
        => Changed((session, now) => session.With(new RealtimeControl.Limit(Some(maxPasses)), now), None).Bind(_ => Delivered(new HudEvent.MaxPassesEdited(maxPasses)));

    private IO<Unit> Delivered(HudEvent raised) => _runs.Value.Bind(static owned => owned.Value.Work.Hud).Traverse(deliver => deliver(raised)).As().Map(static _ => unit);

    // --- [REPORTS]

    public IO<Unit> Control(RealtimeControl control) => Changed((session, now) => session.With(control, now), Some(control));

    protected IO<Unit> Report(RealtimeReport report)
        => report switch {
            RealtimeReport.Pass { Number: var pass, View: var view } => IO.lift(() => ComputeViewportCrc(view))
                .Bind(frame => Changed((session, _) => session.Locked ? session : session with { Pass = pass, Frame = Some(frame) }, None)),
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
            ? from mode in RealtimeHost.Register(TSelf.Definition, typeof(TSelf).GUID, Dispatched<TSelf>)
              from held in RealtimeEngine<TSelf>.s_native.Exchange(state => (Some(mode), state.Instances))
              from released in Scopes.Released(RealtimeEngine<TSelf>.s_native.Exchange(static state => (None, state.Instances)).Map(static _ => unit))
              select unit
            : from plugIn in IO.lift(Session.PlugIn)
              let view = new EngineAssembly(typeof(RealtimeEngineInfo<TSelf>))
              from registered in IO.lift(() => Optional(RealtimeDisplayMode.RegisterDisplayModes(view, plugIn.Id)).ToFin(Fault.Of(RhinoReason.Declined, typeof(TSelf))))
              from released in Scopes.Released(() => RealtimeDisplayMode.UnregisterDisplayModes(view, plugIn.Id))
              select unit).Scoped();

    public static IO<Option<TSelf>> In<TSelf>(RhinoDoc doc, ViewportTarget viewport) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => Viewports.With(doc, viewport, static row => IO.lift(() => RealtimeEngine<TSelf>.s_running.Value.Find(row.Viewport.Id)));

    // --- [NATIVE]

    private static Fin<rhino_status> Dispatched<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => Session.Run(Raised<TSelf>(raised)).Map(static _ => rhino_status.done);

    private static IO<Unit> Raised<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => from kind in IO.lift(Conversions.Known(raised.kind))
           from flushed in unless(kind is rhino_realtime_event_kind.dynamic_mesh, Flushed<TSelf>(raised.instance)).As()
           from handled in kind switch {
               rhino_realtime_event_kind.start => Opened<TSelf>(raised),
               rhino_realtime_event_kind.resize => Hosting<TSelf>(raised.instance, engine => engine.Resized(new Size(raised.width, raised.height)).Map(static _ => unit)),
               rhino_realtime_event_kind.stop => Hosting<TSelf>(raised.instance, static engine => engine.Stopped)
                   .Ensuring(RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.Remove(raised.instance))).Map(static _ => unit)),
               rhino_realtime_event_kind.dynamic_meshes => Batched<TSelf>(raised.instance, static _ => Some(Seq<DynamicMesh>())),
               rhino_realtime_event_kind.dynamic_mesh => IO.lift(() => Copied(raised, new Mesh()))
                   .Bind(mesh => Batched<TSelf>(raised.instance, batch => Some(batch.IfNone(Seq<DynamicMesh>()).Add(mesh)))),
               rhino_realtime_event_kind.settings => Hosting<TSelf>(raised.instance, engine =>
                   IO.lift(Attributes(raised.mode).ToFin(Fault.Of(RhinoReason.Missing, raised.mode))).Bind(attributes => engine.Hooked(static work => work.Settings, attributes))),
               rhino_realtime_event_kind.frame_buffer => Hosting<TSelf>(raised.instance, engine => engine.Hooked(static work => work.Framebuffer, PipelineDefinition.Wrapped((nint)raised.pipeline))),
               rhino_realtime_event_kind.before_objects => Hosting<TSelf>(raised.instance, engine => engine.Hooked(static work => work.BeforeObjects, PipelineDefinition.Wrapped((nint)raised.pipeline))),
               rhino_realtime_event_kind.after_objects => Hosting<TSelf>(raised.instance, engine => engine.Hooked(static work => work.AfterObjects, PipelineDefinition.Wrapped((nint)raised.pipeline))),
               rhino_realtime_event_kind.status_bar => Hosting<TSelf>(raised.instance, engine => (
                   from control in toSeq(HudControl.Items).Find(control => control.Component == raised.component)
                   from gesture in toSeq(HudGesture.Items).Find(gesture => gesture.Click == raised.click)
                   select engine.Clicked(control, gesture)).IfNone(unitIO)),
               rhino_realtime_event_kind.maximum_passes => Hosting<TSelf>(raised.instance, engine => engine.Edited(raised.maximum_passes)),
               rhino_realtime_event_kind.paused => Hosting<TSelf>(raised.instance, engine => engine.Control(new RealtimeControl.Pause(raised.enabled))),
               rhino_realtime_event_kind.locked => Hosting<TSelf>(raised.instance, engine => engine.Control(new RealtimeControl.Lock(raised.enabled))),
               rhino_realtime_event_kind.post_effects => Hosting<TSelf>(raised.instance, engine => engine.Control(new RealtimeControl.Effects(raised.enabled))),
           }
           select unit;

    private static IO<Unit> Opened<TSelf>(rhino_realtime_event raised) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => from doc in IO.lift(Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(raised.document), subject: raised.document))
           from mode in IO.lift(Conversions.Required(RealtimeEngine<TSelf>.s_native.Value.Mode, subject: typeof(TSelf)))
           from window in IO.lift(Conversions.Required(RenderWindow.FromSessionId(raised.session), subject: raised.session))
           from camera in IO.lift(Camera(raised, new ViewInfo(), new ViewportInfo()))
           let engine = new TSelf()
           from added in RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.AddOrUpdate(raised.instance, (engine, None))))
           from started in engine.Started(
               new RealtimeTarget(new Size(raised.width, raised.height), raised.for_capture, window),
               doc,
               camera.View,
               camera.Viewport,
               Attributes(raised.mode),
               Some((mode, raised.instance)),
               Conversions.Present(raised.maximum_passes > 0, raised.maximum_passes))
               | @catch(error => RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.Remove(raised.instance))).Bind(_ => IO.fail<Unit>(error)))
           select unit;

    private static Option<DisplayPipelineAttributes> Attributes(Guid mode)
        => Optional(DisplayModeDescription.GetDisplayMode(mode)).Map(static description => description.DisplayAttributes);

    private static Fin<(ViewInfo View, ViewportInfo Viewport)> Camera(rhino_realtime_event raised, ViewInfo view, ViewportInfo viewport)
        => Native.Value<rhino_realtime_camera>(raised.instance, camera => {
                camera->view = (void*)Interop.NativeNonConstPointer(view.Viewport);
                camera->viewport = (void*)Interop.NativeNonConstPointer(viewport);
                return HostNative.rhino_realtime_camera_read(raised.view, raised.viewport, camera);
            }, view, viewport)
            .Map(camera => Focused(view, viewport, camera));

    private static (ViewInfo View, ViewportInfo Viewport) Focused(ViewInfo view, ViewportInfo viewport, rhino_realtime_camera camera) {
        (view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
            = ((ViewInfoFocalBlurModes)camera.blur, camera.blur_distance, camera.blur_aperture, camera.blur_jitter, camera.blur_samples);
        return (view, viewport);
    }

    private static Fin<DynamicMesh> Copied(rhino_realtime_event raised, Mesh mesh)
        => from copied in Native.Value<byte>(raised.instance, _ => HostNative.rhino_realtime_mesh_read(raised.mesh, (void*)Interop.NativeGeometryNonConstPointer(mesh)), mesh)
           from archived in Native.Rows<rhino_archive, Fin<Material>>(
               raised.instance, static archive => Native.Unarchived<Material>(archive), archive => HostNative.rhino_realtime_material_read(raised.material, *archive))
           from material in archived.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(Material))).Bind(static held => held)
           select new DynamicMesh(mesh, material);

    private static IO<Unit> Hosting<TSelf>(uint instance, Func<RealtimeEngine<TSelf>, IO<Unit>> act) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => IO.lift(() => RealtimeEngine<TSelf>.s_native.Value.Instances.Find(instance).Map(static held => held.Engine).ToFin(Fault.Of(RhinoReason.Missing, instance))).Bind(act);

    private static IO<Unit> Batched<TSelf>(uint instance, Func<Option<Seq<DynamicMesh>>, Option<Seq<DynamicMesh>>> step) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.TrySetItem(instance, held => (held.Engine, step(held.Batch))))).Map(static _ => unit);

    private static IO<Unit> Flushed<TSelf>(uint instance) where TSelf : RealtimeEngine<TSelf>, IDefined<RealtimeDefinition>, new()
        => RealtimeEngine<TSelf>.s_native.Exchange(state => (state.Mode, state.Instances.TrySetItem(instance, static held => (held.Engine, None))))
            .Bind(prior => prior.Instances.Find(instance)
                .Bind(static held => held.Batch.Map(batch => (held.Engine, Batch: batch)))
                .Traverse(static held => held.Engine.Meshed(held.Batch)).As())
            .Map(static _ => unit);
}
