using System.ComponentModel;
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

    private readonly Func<Func<RenderControl, RenderControl>, IO<Unit>> _steer;

    internal ViewportRender(Guid mode, IO<RenderProgress> progress, Func<Func<RenderControl, RenderControl>, IO<Unit>> steer) => (Mode, Progress, _steer) = (mode, progress, steer);

    public Guid Mode { get; }

    public IO<RenderProgress> Progress { get; }

    [Description("Pauses, locks or limits the renderer, as in `control => control with { Paused = true }`")]
    public IO<Unit> Control(Func<RenderControl, RenderControl> change) => _steer(change);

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
                DrawsObjects = Some(native.IsSome),
                Frame = ComputeViewportCrc,
                Shown = native.IfNone(() => _ => IO.lift(SignalRedraw)),
            })
            from attached in unless(native.IsSome, Attached(loop)).As()
            let render = new ViewportRender(Mode.Id, IO.lift(() => loop.Progress), Controlled)
            from registered in unless(target.ForCapture, Scopes.Acquired(
                ViewportRender.s_running.SwapIO(map => map.AddOrUpdate(target.Id, render)).Map(unit),
                _ => ViewportRender.s_running.SwapIO(map => map.Find(target.Id).Exists(row => ReferenceEquals(row, render)) ? map.Remove(target.Id) : map).Map(unit))).As()
            select loop).Scoped().Map(unit);

    private IO<Unit> Attached(RenderLoop loop)
        => from hud in (
                from control in Enum.GetValues<HudControl>()
                from gesture in Enum.GetValues<HudGesture>()
                where loop.Work.Clicked.IsSome || (control is HudControl.Play or HudControl.Pause or HudControl.Lock or HudControl.Unlock && gesture is HudGesture.Left)
                select (Control: control, Gesture: gesture))
            .IterM(row => Clicks(row.Control, row.Gesture).Within(_ => Clicked(row.Control, row.Gesture)))
           from passes in HostEvent.Of<HudMaxPassesChangedEventArgs>(handler => MaxPassesChanged += handler, handler => MaxPassesChanged -= handler)
               .Within(args => Steered(held => held with { Limit = Some(args.MaxPasses) }))
           from settings in loop.Work.Settings.Traverse(react => HostEvent.Of<DisplayPipelineSettingsChangedEventArgs>(
                   handler => OnDisplayPipelineSettingsChanged += handler, handler => OnDisplayPipelineSettingsChanged -= handler)
               .Within(args => react(args.Attributes))).As()
           from framebuffer in loop.Work.Framebuffer.Traverse(draw => HostEvent.Of<InitFramebufferEventArgs>(
                   handler => OnInitFramebuffer += handler, handler => OnInitFramebuffer -= handler)
               .Within(args => draw(args.Pipeline))).As()
           from middleground in loop.Work.Middleground.Traverse(draw => HostEvent.Of<DrawMiddlegroundEventArgs>(
                   handler => OnDrawMiddleground += handler, handler => OnDrawMiddleground -= handler)
               .Within(args => draw(args.Pipeline))).As()
           select unit;

    private HostEvent<Unit> Clicks(HudControl control, HudGesture gesture)
        => (control, gesture) switch {
            (HudControl.Play, HudGesture.Left) => HostEvent.Of(handler => HudPlayButtonLeftClicked += handler, handler => HudPlayButtonLeftClicked -= handler),
            (HudControl.Play, HudGesture.Right) => HostEvent.Of(handler => HudPlayButtonRightClicked += handler, handler => HudPlayButtonRightClicked -= handler),
            (HudControl.Play, HudGesture.Double) => HostEvent.Of(handler => HudPlayButtonDoubleClicked += handler, handler => HudPlayButtonDoubleClicked -= handler),
            (HudControl.Pause, HudGesture.Left) => HostEvent.Of(handler => HudPauseButtonLeftClicked += handler, handler => HudPauseButtonLeftClicked -= handler),
            (HudControl.Pause, HudGesture.Right) => HostEvent.Of(handler => HudPauseButtonRightClicked += handler, handler => HudPauseButtonRightClicked -= handler),
            (HudControl.Pause, HudGesture.Double) => HostEvent.Of(handler => HudPauseButtonDoubleClicked += handler, handler => HudPauseButtonDoubleClicked -= handler),
            (HudControl.Lock, HudGesture.Left) => HostEvent.Of(handler => HudLockButtonLeftClicked += handler, handler => HudLockButtonLeftClicked -= handler),
            (HudControl.Lock, HudGesture.Right) => HostEvent.Of(handler => HudLockButtonRightClicked += handler, handler => HudLockButtonRightClicked -= handler),
            (HudControl.Lock, HudGesture.Double) => HostEvent.Of(handler => HudLockButtonDoubleClicked += handler, handler => HudLockButtonDoubleClicked -= handler),
            (HudControl.Unlock, HudGesture.Left) => HostEvent.Of(handler => HudUnlockButtonLeftClicked += handler, handler => HudUnlockButtonLeftClicked -= handler),
            (HudControl.Unlock, HudGesture.Right) => HostEvent.Of(handler => HudUnlockButtonRightClicked += handler, handler => HudUnlockButtonRightClicked -= handler),
            (HudControl.Unlock, HudGesture.Double) => HostEvent.Of(handler => HudUnlockButtonDoubleClicked += handler, handler => HudUnlockButtonDoubleClicked -= handler),
            (HudControl.ProductName, HudGesture.Left) => HostEvent.Of(handler => HudProductNameLeftClicked += handler, handler => HudProductNameLeftClicked -= handler),
            (HudControl.ProductName, HudGesture.Right) => HostEvent.Of(handler => HudProductNameRightClicked += handler, handler => HudProductNameRightClicked -= handler),
            (HudControl.ProductName, HudGesture.Double) => HostEvent.Of(handler => HudProductNameDoubleClicked += handler, handler => HudProductNameDoubleClicked -= handler),
            (HudControl.StatusText, HudGesture.Left) => HostEvent.Of(handler => HudStatusTextLeftClicked += handler, handler => HudStatusTextLeftClicked -= handler),
            (HudControl.StatusText, HudGesture.Right) => HostEvent.Of(handler => HudStatusTextRightClicked += handler, handler => HudStatusTextRightClicked -= handler),
            (HudControl.StatusText, HudGesture.Double) => HostEvent.Of(handler => HudStatusTextDoubleClicked += handler, handler => HudStatusTextDoubleClicked -= handler),
            (HudControl.Time, HudGesture.Left) => HostEvent.Of(handler => HudTimeLeftClicked += handler, handler => HudTimeLeftClicked -= handler),
            (HudControl.Time, HudGesture.Right) => HostEvent.Of(handler => HudTimeRightClicked += handler, handler => HudTimeRightClicked -= handler),
            (HudControl.Time, HudGesture.Double) => HostEvent.Of(handler => HudTimeDoubleClicked += handler, handler => HudTimeDoubleClicked -= handler),
            (HudControl.PostEffectsOn, HudGesture.Left) => HostEvent.Of(handler => HudPostEffectsOnButtonLeftClicked += handler, handler => HudPostEffectsOnButtonLeftClicked -= handler),
            (HudControl.PostEffectsOn, HudGesture.Right) => HostEvent.Of(handler => HudPostEffectsOnButtonRightClicked += handler, handler => HudPostEffectsOnButtonRightClicked -= handler),
            (HudControl.PostEffectsOn, HudGesture.Double) => HostEvent.Of(handler => HudPostEffectsOnButtonDoubleClicked += handler, handler => HudPostEffectsOnButtonDoubleClicked -= handler),
            (HudControl.PostEffectsOff, HudGesture.Left) => HostEvent.Of(handler => HudPostEffectsOffButtonLeftClicked += handler, handler => HudPostEffectsOffButtonLeftClicked -= handler),
            (HudControl.PostEffectsOff, HudGesture.Right) => HostEvent.Of(handler => HudPostEffectsOffButtonRightClicked += handler, handler => HudPostEffectsOffButtonRightClicked -= handler),
            (HudControl.PostEffectsOff, HudGesture.Double) => HostEvent.Of(handler => HudPostEffectsOffButtonDoubleClicked += handler, handler => HudPostEffectsOffButtonDoubleClicked -= handler),
        };

    internal IO<bool> Resized(Size size) => Changed((held, now) => held.Resized(size, now));

    internal IO<Unit> Stopped => Scopes.Clear(_loops).Ensuring(Scopes.Clear(_attributes));

    internal IO<Unit> Hooked<T>(Func<RenderWork, Option<Func<T, IO<Unit>>>> hook, T value)
        => IO.lift(() => _loops.Value.Bind(owned => hook(owned.Value.Work)))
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

    public override bool HudShow() => Mode.Hud.HasFlag(HudParts.Shown);

    public override bool HudShowControls() => Mode.Hud.HasFlag(HudParts.Controls);

    public override string HudProductName() => Name;

    public override string HudCustomStatusText() => Conversions.Unset(Running.Bind(static progress => progress.Status));

    public override bool HudShowCustomStatusText() => Shows(HudParts.StatusText, static progress => progress.Status.IsSome);

    public override int HudLastRenderedPass() => Running.Map(static progress => progress.Pass).IfNone(base.HudLastRenderedPass);

    public override bool HudShowPasses() => Shows(HudParts.Passes, static _ => true);

    public override int HudMaximumPasses() => Running.Bind(static progress => progress.Limit).IfNone(base.HudMaximumPasses);

    public override bool HudShowMaxPasses() => Shows(HudParts.MaximumPasses, static progress => progress.Limit.IsSome);

    public override bool HudAllowEditMaxPasses() => Shows(HudParts.MaximumPassesEdit, static progress => progress.Limit.IsSome);

    public override bool HudRendererPaused() => Running.Exists(static progress => progress.PausedAt.IsSome);

    public override bool HudRendererLocked() => Running.Exists(static progress => progress.Locked);

    public override DateTime HudStartTime() => Running.Map(static progress => progress.Started.ToDateTimeUtc()).IfNone(base.HudStartTime);

    private bool Shows(HudParts part, Func<RenderProgress, bool> known) => Mode.Hud.HasFlag(part) && Running.Exists(known);

    // --- [CONTROL]

    internal IO<Unit> Clicked(HudControl control, HudGesture gesture)
        => from steered in (control, gesture) switch {
            (HudControl.Play or HudControl.Pause, HudGesture.Left) => Steered(held => held with { Paused = control is HudControl.Pause }),
            (HudControl.Lock or HudControl.Unlock, HudGesture.Left) => Steered(held => held with { Locked = control is HudControl.Lock }),
            _ => unitIO,
        }
           from heard in IO.lift(() => _loops.Value.Bind(static owned => owned.Value.Work.Clicked)).Bind(active => active.Map(react => react(control, gesture)).IfNone(unitIO))
           select unit;

    internal IO<Unit> Steered(Func<RenderControl, RenderControl> change) => Changed((held, now) => held.With(change(held.Control), now)).Map(unit);

    private IO<Unit> Controlled(Func<RenderControl, RenderControl> change)
        => from asked in IO.lift(() => Running.Map(held => (From: held.Control, To: change(held.Control))))
           from steered in Steered(change)
           from told in unless(Mode.DrawsObjects && Native.Available, asked.ToSeq().Bind(held => Seq<(bool Differs, Action Tell)>(
                   (held.From.Paused != held.To.Paused, () => Paused = held.To.Paused),
                   (held.From.Locked != held.To.Locked, () => Locked = held.To.Locked),
                   (held.From.Effects != held.To.Effects, () => PostEffectsOn = held.To.Effects),
                   (held.From.Limit != held.To.Limit, () => MaxPasses = Conversions.Unset(held.To.Limit))))
               .Filter(static row => row.Differs).IterM(static row => IO.lift(row.Tell))).As()
           select unit;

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
