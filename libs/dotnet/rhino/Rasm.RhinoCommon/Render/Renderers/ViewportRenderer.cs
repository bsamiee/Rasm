using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportRender {
    internal static readonly Atom<HashMap<Guid, ViewportRender>> s_running = Atom(HashMap<Guid, ViewportRender>());

    private readonly Func<RenderControl, IO<Unit>> _control;

    internal ViewportRender(Guid mode, IO<RenderProgress> progress, Func<RenderControl, IO<Unit>> control) => (Mode, Progress, _control) = (mode, progress, control);

    public Guid Mode { get; }

    public IO<RenderProgress> Progress { get; }

    public IO<Unit> Control(RenderControl control) => _control(control);

    public static IO<Option<ViewportRender>> In(RhinoDoc doc, ViewportTarget viewport)
        => Viewports.With(doc, viewport, static row => IO.lift(() => s_running.Value.Find(row.Viewport.Id)));
}

internal sealed class ViewportRenderer<TEngine> : RealtimeDisplayMode where TEngine : IDefined<RenderEngine> {
    private static readonly RenderEngine s_engine = TEngine.Definition;

    internal static ViewportMode Mode { get; } = s_engine.Viewport.ToFin(Fault.Of(RhinoReason.Missing, typeof(ViewportMode))).ThrowIfFail();

    internal static string Name => s_engine.Caption.Local;

    private readonly Ref<Option<Owned<RenderLoop>>> _loops = Ref(Option<Owned<RenderLoop>>.None);
    private readonly Ref<Option<Owned<DisplayPipelineAttributes>>> _attributes = Ref(Option<Owned<DisplayPipelineAttributes>>.None);

    internal Option<RenderProgress> Running => _loops.Value.Map(static owned => owned.Value.Progress);

    // --- [LIFECYCLE]

    public override void PostConstruct() => SetUseDrawOpenGl(Mode.OpenGl);

    public override bool DrawOpenGl() => Mode.OpenGl;

    public override bool UseFastDraw() => Mode.FastDraw;

    public override void CreateWorld(RhinoDoc doc, ViewInfo viewInfo, DisplayPipelineAttributes displayPipelineAttributes)
        => ignore(Session.Run(Scopes.Replace(_attributes, use(() => SceneQueue.Copied(displayPipelineAttributes))).Scoped()));

    public override bool StartRenderer(int w, int h, RhinoDoc doc, ViewInfo view, ViewportInfo viewportInfo, bool forCapture, RenderWindow renderWindow) {
        Option<DisplayPipelineAttributes> attributes = _attributes.Value.Map(static held => held.Value);
        return Session.Run(Started(new RenderTarget.Viewport(viewportInfo.Id, attributes, forCapture), new Size(w, h), doc, renderWindow, IO.pure((view, viewportInfo)),
            Conversions.Present(MaxPasses > 0, MaxPasses) | attributes.Bind(static held => Conversions.Present(held.RealtimeRenderPasses > 0, held.RealtimeRenderPasses)), None)).IsSucc;
    }

    public override bool OnRenderSizeChanged(int width, int height) => Session.Run(Resized(new Size(width, height))).IfFail(alternative: false);

    public override void ShutdownRenderer() => ignore(Session.Run(Stopped));

    public override void GetRenderSize(out int width, out int height) => (width, height) = Running.Map(static progress => (progress.Size.Width, progress.Size.Height)).IfNone((0, 0));

    internal IO<Unit> Started(
        RenderTarget.Viewport target, Size size, RhinoDoc doc, RenderWindow window, IO<(ViewInfo View, ViewportInfo Viewport)> lent, Option<int> limit,
        Option<Func<RenderProgress, IO<Unit>>> native)
        => Scopes.Replace(_loops,
            from held in lent
            from shown in IO.lift(() => CameraSource.Viewed(held.View, doc))
            from camera in IO.lift(() => CameraSource.Viewed(held.Viewport, size, shown.Unit, shown.Blur))
            from loop in RenderLoop.Started(new RenderOpening(s_engine, doc, target, window, held.View, camera) {
                Limit = limit,
                Frame = ComputeViewportCrc,
                Shown = native.IfNone(() => _ => IO.lift(SignalRedraw)),
            })
            from reachable in IO.lift(loop.Work.Viewport.Reachable(native.IsSome))
            from attached in unless(native.IsSome, Attached(loop)).As()
            let render = new ViewportRender(Mode.Id, IO.lift(() => loop.Progress), Control)
            from registered in unless(target.ForCapture, Scopes.Acquired(
                ViewportRender.s_running.SwapIO(map => map.AddOrUpdate(target.Id, render)).Map(unit),
                _ => ViewportRender.s_running.SwapIO(map => map.Find(target.Id).Exists(row => ReferenceEquals(row, render)) ? map.Remove(target.Id) : map).Map(unit))).As()
            select loop).Scoped().Map(unit);

    private IO<Unit> Attached(RenderLoop loop)
        => from hud in (
                from control in toSeq(HudControl.Items)
                from gesture in toSeq(HudGesture.Items)
                where (control.Act.IsSome && gesture == HudGesture.Left) || loop.Work.Viewport.Hud.IsSome
                select (Control: control, Gesture: gesture))
            .IterM(row => row.Gesture.Of(row.Control)(this).Within(_ => Clicked(row.Control, row.Gesture)))
           from passes in HostEvent.Of<HudMaxPassesChangedEventArgs>(handler => MaxPassesChanged += handler, handler => MaxPassesChanged -= handler)
               .Within(args => Edited(args.MaxPasses))
           from settings in loop.Work.Viewport.Settings.Traverse(react => HostEvent.Of<DisplayPipelineSettingsChangedEventArgs>(
                   handler => OnDisplayPipelineSettingsChanged += handler, handler => OnDisplayPipelineSettingsChanged -= handler)
               .Within(args => react(args.Attributes))).As()
           from framebuffer in loop.Work.Viewport.Framebuffer.Traverse(draw => HostEvent.Of<InitFramebufferEventArgs>(
                   handler => OnInitFramebuffer += handler, handler => OnInitFramebuffer -= handler)
               .Within(args => draw(args.Pipeline))).As()
           from middleground in loop.Work.Viewport.Middleground.Traverse(draw => HostEvent.Of<DrawMiddlegroundEventArgs>(
                   handler => OnDrawMiddleground += handler, handler => OnDrawMiddleground -= handler)
               .Within(args => draw(args.Pipeline))).As()
           select unit;

    internal IO<bool> Resized(Size size) => Changed((held, now) => held.Resized(size, now));

    internal IO<Unit> Stopped => Scopes.Clear(_loops).Ensuring(Scopes.Clear(_attributes));

    internal IO<Unit> Hooked<T>(Func<ViewportHooks, Option<Func<T, IO<Unit>>>> hook, T value)
        => IO.lift(() => _loops.Value.Bind(owned => hook(owned.Value.Work.Viewport)))
            .Bind(active => active.Map(react => react(value)).IfNone(unitIO));

    // --- [FRAMES]

    public override bool IsRendererStarted() => Running.IsSome;

    public override bool IsFrameBufferAvailable(ViewInfo view)
        => Running.Exists(progress => progress.Frame.Exists(frame => progress.Locked || progress.ForCapture || frame == ComputeViewportCrc(view)));

    public override bool IsCompleted() => Running.Exists(static progress => progress.Completed);

    public override int LastRenderedPass() => Running.Map(static progress => progress.Pass).IfNone(base.LastRenderedPass);

    public override bool ShowCaptureProgress() => Mode.CaptureProgress;

    public override double CaptureProgress() => Running.Bind(static progress => progress.Share).IfNone(base.CaptureProgress);

    // --- [HUD]

    public override bool HudShow() => Shows(HudPart.Shown);

    public override bool HudShowControls() => Shows(HudPart.Controls);

    public override string HudProductName() => Name;

    public override string HudCustomStatusText() => Conversions.Unset(Running.Bind(static progress => progress.Status));

    public override bool HudShowCustomStatusText() => Shows(HudPart.StatusText);

    public override int HudLastRenderedPass() => Running.Map(static progress => progress.Pass).IfNone(base.HudLastRenderedPass);

    public override bool HudShowPasses() => Shows(HudPart.Passes);

    public override int HudMaximumPasses() => Running.Bind(static progress => progress.Limit).IfNone(base.HudMaximumPasses);

    public override bool HudShowMaxPasses() => Shows(HudPart.MaximumPasses);

    public override bool HudAllowEditMaxPasses() => Shows(HudPart.MaximumPassesEdit);

    public override bool HudRendererPaused() => Running.Exists(static progress => progress.PausedAt.IsSome);

    public override bool HudRendererLocked() => Running.Exists(static progress => progress.Locked);

    public override DateTime HudStartTime() => Running.Map(static progress => progress.Started.ToDateTimeUtc()).IfNone(base.HudStartTime);

    private bool Shows(HudPart part) => Mode.Hud.Contains(part) && part.Visible(Running);

    // --- [CONTROL]

    internal IO<Unit> Clicked(HudControl control, HudGesture gesture)
        => control.Act.Filter(_ => gesture == HudGesture.Left).Traverse(act => Changed((held, now) => held.With(act, now))).As()
            .Bind(_ => Hooked(static drawing => drawing.Hud, new HudEvent.Clicked(control, gesture)));

    internal IO<Unit> Edited(int maxPasses)
        => Changed((held, now) => held.With(new RenderControl.Limit(Some(maxPasses)), now))
            .Bind(_ => Hooked(static drawing => drawing.Hud, new HudEvent.MaxPassesEdited(maxPasses)));

    internal IO<Unit> Control(RenderControl control)
        => Changed((held, now) => held.With(control, now)).Bind(_ => unless(Mode.DrawsObjects && Native.Available, IO.lift(() => control switch {
            RenderControl.Pause { Paused: var paused } => ignore(Paused = paused),
            RenderControl.Lock { Locked: var locked } => ignore(Locked = locked),
            RenderControl.Effects { Shown: var shown } => ignore(PostEffectsOn = shown),
            RenderControl.Limit { Passes: var passes } => ignore(MaxPasses = Conversions.Unset(passes)),
        })).As());

    private IO<bool> Changed(Func<RenderProgress, NodaTime.Instant, RenderProgress> change)
        => IO.lift(() => _loops.Value).Bind(active => active.Traverse(owned => owned.Value.Change(change)).As()).Map(static changed => changed.IsSome);
}

internal sealed class ViewportRendererInfo<TEngine> : RealtimeDisplayModeClassInfo where TEngine : IDefined<RenderEngine> {
    public override string Name => ViewportRenderer<TEngine>.Name;
    public override Guid GUID => ViewportRenderer<TEngine>.Mode.Id;
    public override bool DrawOpenGl => ViewportRenderer<TEngine>.Mode.OpenGl;
    public override DisplayTechnology RequiredDisplayTechnology => ViewportRenderer<TEngine>.Mode.Technology;
    public override Type RealtimeDisplayModeType => typeof(ViewportRenderer<TEngine>);
}
