using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class EnginePipeline : RenderPipeline {

    private sealed class ExecutionControl(Func<Guid, IO<bool>> ready) : PostEffectExecutionControl {
        public override bool ReadyToExecutePostEffect(Guid pep_id) => Session.Run(ready(pep_id)).IfFail(alternative: false);
    }

    private sealed record Progressed(string Text, float Done, int Pass, HashMap<Guid, int> Executed, bool Ready);

    private sealed class EngineContext(string caption) : AsyncRenderContext {
        private readonly CancellationTokenSource _cancellation = new();
        private readonly Ref<Option<Owned<RenderWork>>> _works = Ref(Option<Owned<RenderWork>>.None);
        private readonly Atom<Option<ExecutionControl>> _control = Atom(Option<ExecutionControl>.None);
        private readonly Atom<Progressed> _progress = Atom(new Progressed(caption, 0f, 0, [], Ready: false));

        public Option<RenderWork> Work => _works.Value.Map(static owned => owned.Value);

        public IO<bool> Start(RenderWindow window, IO<RenderWork> open, LocalizeStringPair caption)
            => (from work in Scopes.Replace(_works, open).Scoped()
                from control in (work.Effects switch {
                    EffectGate.Always => Option<EffectGate>.None,
                    EffectGate.PerPass or EffectGate.When => Some(work.Effects),
                }).Traverse(gate => IO.lift(() => new ExecutionControl(effect => Ready(gate, effect)))
                    .Bind(registered => IO.lift(() => window.RegisterPostEffectExecutionControl(registered)).Map(_ => registered))).As()
                from held in _control.SwapIO(_ => control)
                from started in IO.lift(() => StartRenderThread(() => Rendered(window, work.Render, caption.Local), caption.English))
                select started)
            .Catch(error => Calls.Each(Seq(IO.lift(StopRendering), Scopes.Clear(_works).Scoped())).Map(static _ => unit) >> IO.fail<bool>(error)).As();

        public IO<Unit> Reported(RenderFrame frame, RenderReport report)
            => from valid in IO.lift<Unit>(report switch {
                RenderReport.Pass { Number: var number, Of: var of } => Fault.Unless(of > 0 && number >= 0 && number <= of, RhinoReason.OutOfRange, (number, of)),
                RenderReport.Portion { Done: var done } => Fault.Unless(done is >= 0d and <= 1d, RhinoReason.OutOfRange, done),
                RenderReport.Status => unit,
            })
               from next in _progress.SwapIO(held => report switch {
                   RenderReport.Pass { Number: var number, Of: var of } => held with { Done = number / (float)of, Pass = number },
                   RenderReport.Portion { Done: var done } => held with { Done = (float)done },
                   RenderReport.Status { Text: var text } => held with { Text = text },
               })
               from shown in frame.Progress(next.Text, next.Done)
               select unit;

        private IO<bool> Ready(EffectGate gate, Guid effect)
            => gate switch {
                EffectGate.Always => IO.pure(value: true),
                EffectGate.PerPass => _progress.SwapIO(held => held.Pass > 0 && !held.Executed.Find(effect).Exists(seen => seen == held.Pass)
                    ? held with { Executed = held.Executed.AddOrUpdate(effect, held.Pass), Ready = true }
                    : held with { Ready = false }).Map(static held => held.Ready),
                EffectGate.When { Ready: var ready } => ready(effect),
            };

        public override void StopRendering() => ignore(Session.Run(Calls.Each(Seq(IO.lift(_cancellation.Cancel), IO.lift(JoinRenderThread), IO.lift(base.StopRendering)))));

        protected override void Dispose(bool isDisposing)
            => ignore(Session.Run(Calls.Each((isDisposing ? Seq(Scopes.Clear(_works).Scoped(), _control.SwapIO(static _ => None).Map(static _ => unit), IO.lift(_cancellation.Dispose)) : Seq<IO<Unit>>())
                .Add(IO.lift(() => base.Dispose(isDisposing))))));

        private Unit Rendered(RenderWindow window, IO<Unit> render, string caption)
            => ignore(Session.Run(
                from answer in IO.liftVAsync(() => render.RunAsync(_cancellation.Token)).Map<rhino_render_outcome>(_ =>
                    _cancellation.IsCancellationRequested ? rhino_render_outcome.canceled : rhino_render_outcome.completed)
                    | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(rhino_render_outcome.canceled))
                    | @catch(error => IO.lift(() => Session.Failed(error, caption)).Map(static _ => rhino_render_outcome.failed))
                from ended in when(answer is rhino_render_outcome.completed, IO.lift(() => window.SetProgress(caption, 1f))).As()
                    .Ensuring(IO.lift(() => Ended(window, answer)))
                select unit));

        private static Fin<Unit> Ended(RenderWindow window, rhino_render_outcome outcome)
            => Native.Available
                ? Native.Value<byte>(window.SessionId, _ => HostNative.rhino_render_window_finish(window.SessionId, outcome), window).Map(static _ => unit)
                : Try.lift(() => window.EndAsyncRender(outcome is rhino_render_outcome.failed
                    ? RenderWindow.RenderSuccessCode.Failed : RenderWindow.RenderSuccessCode.Completed)).Run();
    }

    // --- [STATE]

    internal sealed record Region(ViewportRef Port, Rectangle Area, RegionOutput Output) {
        internal Size ViewportSize { get; } = Port.Viewport.Size;
    }

    private readonly RhinoDoc _document;
    private readonly RenderEngine _engine;
    private readonly RenderStart _start;
    private readonly bool _preview;
    private readonly Option<Region> _region;
    private readonly Option<CameraView> _camera;
    private readonly EngineContext _context;

    private EnginePipeline(
        RhinoDoc doc, PlugIn plugIn, RunMode mode, RenderEngine engine, RenderStart start, bool preview,
        Option<Region> region, Size size, EngineContext context, Option<CameraView> camera)
        : this(doc, plugIn, mode, engine, start, preview, region, size, context, context, camera) { }

    private EnginePipeline(
        RhinoDoc doc, PlugIn plugIn, RunMode mode, RenderEngine engine, RenderStart start, bool preview,
        Option<Region> region, Size size, EngineContext context, AsyncRenderContext handed, Option<CameraView> camera)
        : base(
            doc,
            mode,
            plugIn,
            size,
            engine.Caption.Local,
            engine.RenderChannels
                .Choose(static channel => channel switch {
                    RenderChannel.Standard { Channel: var held } => Some(held),
                    RenderChannel.Custom => Option<RenderWindow.StandardChannels>.None,
                })
                .Fold(Rhino.Render.RenderWindow.StandardChannels.None, static (channels, channel) => channels | channel),
            reuseRenderWindow: false,
            clearLastRendering: false,
            ref handed) => (_document, _engine, _start, _preview, _region, _context, _camera) = (doc, engine, start, preview, region, context, camera);

    // --- [RENDERS]

    internal static IO<Guid> Start(RhinoDoc doc, RenderEngine engine, RenderStart start, RunMode mode, bool preview)
        => start switch {
            RenderStart.Full => Run(doc, engine, start, mode, preview, None, static id => IO.pure(id), None),
            RenderStart.Region region => region.Framed(doc, (port, area) =>
                IO.lift(area).Bind(rectangle => Run(doc, engine, start, mode, preview, Some(new Region(port, rectangle, region.Output)), static id => IO.pure(id), None))),
        };

    internal static IO<T> Run<T>(RhinoDoc doc, RenderEngine engine, RenderStart start, RunMode mode, bool preview, Option<Region> region, Func<Guid, IO<T>> finished,
        Option<CameraView> camera)
        => (from plugIn in IO.lift(Session.PlugIn)
            from context in Scopes.Acquired(IO.lift(() => new EngineContext(engine.Caption.Local)), context => when(mode is RunMode.Scripted, IO.lift(context.Dispose).OnMainThread).As())
            from pipeline in Scopes.Acquired(
                IO.lift(() => new EnginePipeline(doc, plugIn, mode, engine, start, preview, region, Sized(doc, region), context, camera)).OnMainThread,
                static opened => IO.lift(opened.Dispose).OnMainThread)
            from confirmed in engine.ConfirmationSeconds.Traverse(seconds => IO.lift(() => ignore(pipeline.ConfirmationSeconds = seconds)).OnMainThread).As()
            from code in IO.lift(() => region
                .Map(held => held.Output is RegionOutput.Enlarged ? pipeline.Render() : pipeline.RenderWindow(held.Port.View, held.Area, held.Output is RegionOutput.Viewport))
                .IfNone(pipeline.Render)).OnMainThread
            from ended in IO.lift(() => pipeline.CommandResult().ToFin(LocalizeRenderReturnCode(code)).Map(_ => pipeline.RenderSessionId)).OnMainThread
            from value in finished(ended)
            select value).Bracket();

    private static Size Sized(RhinoDoc doc, Option<Region> region)
        => region
            .Map(held => (held.Output, held.Area, Whole: RenderSize(doc)) switch {
                (RegionOutput.Enlarged, { Width: > 0 } area, var whole) =>
                    new Size(whole.Width, (int)double.Round(whole.Width * (double)area.Height / area.Width, MidpointRounding.ToEven)),
                (_, var area, _) => area.Size,
            })
            .IfNone(() => RenderSize(doc, fromRenderSources: true));

    // --- [CALLBACKS]

    protected override bool OnRenderBegin() => Begin(None);

    protected override bool OnRenderBeginQuiet(Size imageSize) => Begin(imageSize);

    protected override bool OnRenderWindowBegin(RhinoView view, Rectangle rectangle) => Begin(None);

    protected override void OnRenderEnd(RenderEndEventArgs e) => _context.StopRendering();

    protected override bool ContinueModal() => _context.RenderThread is { IsAlive: true };

    public override bool SupportsPause() => _context.Work.Exists(static work => work.Pause.IsSome);

    public override void PauseRendering() => Paused(static pause => pause.Hold);

    public override void ResumeRendering() => Paused(static pause => pause.Resume);

    private void Paused(Func<(IO<Unit> Hold, IO<Unit> Resume), IO<Unit>> change, [CallerMemberName] string member = "")
        => ignore(Session.Run(_context.Work.Bind(static work => work.Pause).Traverse(change).As(), member));

    // --- [STARTS]

    private bool Begin(Option<Size> quiet, [CallerMemberName] string member = "")
        => Session.Run(
            IO.lift(() => Conversions.Required(Rhino.Render.RenderWindow.FromSessionId(RenderSessionId)))
                .Bind(window => _context.Start(window, Opened(window, RenderFrame.Of(window), quiet), _engine.Caption)),
            member).IfFail(alternative: false);

    private IO<RenderWork> Opened(RenderWindow window, RenderFrame frame, Option<Size> quiet)
        => _camera.Match(
            Some: camera => Opened(window, frame, quiet, camera),
            None: () => _start switch {
                RenderStart.Full => IO.env.Bind(scope =>
                    (from source in use(() => new RenderSourceView(_document))
                     from view in use(Calls.Of(source.GetViewInfo))
                     from camera in IO.lift(CameraSource.Viewed(view.Viewport, view.Viewport.ScreenPort.Size, _document.ModelUnits, Some(FocalBlur.Of(view))))
                     from work in Opened(window, frame, quiet, camera).Scoped(Some(scope))
                     select work).Bracket()),
                RenderStart.Region region => new CameraSource.Port(region.Viewport).Read(_document).Bind(camera =>
                    IO.lift(_region.Match(Some: held => camera.Cropped(held.Area), None: Fin<CameraView> () => camera))
                        .Bind(sized => Opened(window, frame, quiet, sized))),
            });

    private IO<RenderWork> Opened(RenderWindow window, RenderFrame frame, Option<Size> quiet, CameraView camera)
        => from size in frame.Size
           from channels in ChannelPlan.Applied(frame, _engine.RenderChannels, _engine.InitialChannel, _engine.HostWireframe)
           from sized in IO.lift(camera.Pixels == size ? camera : camera.Sized(size))
           from view in use(IO.lift(sized.Info))
           from applied in IO.lift(() => window.SetView(view))
           from wired in when(_engine.HostWireframe, Calls.Accepted(() =>
               window.AddWireframeChannel(_document, view.Viewport, size, new Rectangle(System.Drawing.Point.Empty, size)))).As()
           from feed in SceneFeed.Of(new FeedSource.Document(_document, view), _engine.Feed)
           from world in feed.World
           from work in _engine.Open(new EngineStart(_document, _start, _preview, frame, sized, feed) {
               Quiet = quiet,
               Channels = channels,
               Report = report => _context.Reported(frame, report),
           })
           select work;
}
