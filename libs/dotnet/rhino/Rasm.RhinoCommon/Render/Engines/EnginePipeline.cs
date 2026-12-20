using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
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

    // --- [WORK]

    private sealed class ExecutionControl(Func<Guid, IO<bool>> ready) : PostEffectExecutionControl {
        public override bool ReadyToExecutePostEffect(Guid pep_id) => Session.Run(ready(pep_id)).IfFail(alternative: false);
    }

    private sealed record Progress(string Text, float Done, int Pass, HashSet<Guid> Executed, bool Ready);

    private sealed class EngineContext(LocalizeStringPair caption) : AsyncRenderContext {
        private readonly EnvIO _lifetime = EnvIO.New(token: CancellationToken.None);
        private readonly Ref<Option<Owned<RenderWork>>> _works = Ref(Option<Owned<RenderWork>>.None);
        private readonly Atom<Progress> _progress = Atom(new Progress(caption.Local, 0f, 0, [], Ready: false));

        internal Option<(IO<Unit> Hold, IO<Unit> Resume)> Pause => _works.Value.Bind(static owned => owned.Value.Pause);

        internal IO<bool> Start(RenderWindow window, IO<RenderWork> open)
            => (from work in Scopes.Replace(_works,
                    from opened in open
                    from registered in opened.Effects switch {
                        EffectGate.Always => unitIO,
                        EffectGate.PerPass => Register(window, Ready),
                        EffectGate.When { Ready: var ready } => Register(window, ready),
                    }
                    select opened)
                from started in Calls.Accepted(() => StartRenderThread(() => Rendered(window, work.Render), caption.English))
                select true).Scoped(Some(_lifetime))
                .Catch(error => IO.fail<bool>(error).Ensuring(IO.lift(StopRendering) >> Scopes.Clear(_works))).As();

        private static IO<Unit> Register(RenderWindow window, Func<Guid, IO<bool>> ready)
            => use(() => new ExecutionControl(ready)).Bind(control => IO.lift(() => window.RegisterPostEffectExecutionControl(control)));

        private IO<bool> Ready(Guid effect)
            => _progress.SwapIO(held => held.Pass > 0 && !held.Executed.Contains(effect)
                ? held with { Executed = held.Executed.Add(effect), Ready = true }
                : held with { Ready = false }).Map(static held => held.Ready);

        internal IO<Unit> Report(RenderFrame frame, RenderReport report)
            => from valid in IO.lift<Unit>(report switch {
                RenderReport.Pass { Number: var number, Of: var of } => Fault.Unless(of > 0 && number >= 0 && number <= of, RhinoReason.OutOfRange, (number, of)),
                RenderReport.Portion { Done: var done } => Fault.Unless(done is >= 0d and <= 1d, RhinoReason.OutOfRange, done),
                RenderReport.Status => unit,
            })
               from next in _progress.SwapIO(held => report switch {
                   RenderReport.Pass { Number: var number, Of: var of } => held with { Done = number / (float)of, Pass = number, Executed = held.Pass == number ? held.Executed : [] },
                   RenderReport.Portion { Done: var done } => held with { Done = (float)done },
                   RenderReport.Status { Text: var text } => held with { Text = text },
               })
               from shown in frame.Progress(next.Text, next.Done)
               select unit;

        public override void StopRendering()
            => ignore(Session.Run(Calls.Each([IO.lift(base.StopRendering), IO.lift(_lifetime.Source.Cancel), unless(RenderThread == Thread.CurrentThread, IO.lift(JoinRenderThread)).As()])));

        protected override void Dispose(bool isDisposing)
            => ignore(Session.Run(when(isDisposing, IO.lift(StopRendering).Ensuring(IO.lift(_lifetime.Dispose))).As().Ensuring(IO.lift(() => base.Dispose(isDisposing)))));

        private Unit Rendered(RenderWindow window, IO<Unit> render)
            => ignore(Session.Run(
                from answer in render.Bracket().Scoped(Some(_lifetime)).Map(_ =>
                    _lifetime.Token.IsCancellationRequested ? rhino_render_outcome.canceled : rhino_render_outcome.completed)
                    | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(rhino_render_outcome.canceled))
                    | @catch(error => IO.lift(() => Session.Failed(error, caption.Local)).Map(static _ => rhino_render_outcome.failed))
                from ended in when(answer is rhino_render_outcome.completed, IO.lift(() => window.SetProgress(caption.Local, 1f))).As()
                    .Ensuring(IO.lift(() => Ended(window, answer)))
                select unit));

        private static Fin<Unit> Ended(RenderWindow window, rhino_render_outcome outcome)
            => Native.Available
                ? Native.Value<Unit>(window.SessionId, _ => HostNative.rhino_render_window_finish(window.SessionId, outcome), window)
                : Try.lift(() => window.EndAsyncRender(outcome is rhino_render_outcome.failed
                    ? RenderWindow.RenderSuccessCode.Failed : RenderWindow.RenderSuccessCode.Completed)).Run();
    }

    // --- [PIPELINE]

    private readonly RenderSource _source;
    private readonly RenderEngine _engine;
    private readonly bool _preview;
    private readonly EngineContext _context;

    private EnginePipeline(PlugIn plugIn, RenderSource source, RenderEngine engine, RunMode mode, bool preview, EngineContext context, AsyncRenderContext handed)
        : base(source.Document, mode, plugIn, source.Crop.Map(static crop => crop.Extent).IfNone(() => RenderSize(source.Document, fromRenderSources: true)), engine.Caption.Local,
            engine.RenderChannels.Fold(Rhino.Render.RenderWindow.StandardChannels.None, static (channels, row) => row is RenderChannel.Standard channel ? channels | channel.Channel : channels),
            reuseRenderWindow: false, clearLastRendering: false, ref handed)
        => (_source, _engine, _preview, _context) = (source, engine, preview, context);

    internal static IO<Guid> Start(RhinoDoc doc, RenderEngine engine, RenderStart start, RunMode mode, bool preview)
        => start.Within(doc, None, source => Run<Guid>(source, engine, mode, preview, IO.pure));

    internal static IO<T> Run<T>(RenderSource source, RenderEngine engine, RunMode mode, bool preview, Func<Guid, IO<T>> finished)
        => (from plugIn in IO.lift(Session.PlugIn)
            from pipeline in Scopes.Acquired(
                Scopes.Transfer(() => new EngineContext(engine.Caption), context => IO.lift(() => new EnginePipeline(plugIn, source, engine, mode, preview, context, context))).OnMainThread,
                opened => IO.lift(opened.Dispose).Ensuring(when(mode is RunMode.Scripted, IO.lift(opened._context.Dispose))).OnMainThread)
            from session in IO.lift(() => {
                engine.ConfirmationSeconds.Iter(seconds => pipeline.ConfirmationSeconds = seconds);
                RenderReturnCode code = source.Crop.Filter(static crop => crop.Output is not RegionOutput.Enlarged)
                    .Map(crop => pipeline.RenderWindow(crop.View, crop.Area, crop.Output is RegionOutput.Viewport)).IfNone(pipeline.Render);
                return pipeline.CommandResult().ToFin(LocalizeRenderReturnCode(code)).Map(_ => pipeline.RenderSessionId);
            }).OnMainThread
            from value in finished(session)
            select value).Bracket();

    // --- [CALLBACKS]

    protected override bool OnRenderBegin() => Begin(None);

    protected override bool OnRenderBeginQuiet(Size imageSize) => Begin(imageSize);

    protected override bool OnRenderWindowBegin(RhinoView view, Rectangle rectangle) => Begin(None);

    protected override void OnRenderEnd(RenderEndEventArgs e) => _context.StopRendering();

    protected override bool ContinueModal() => _context.RenderThread is { IsAlive: true };

    public override bool SupportsPause() => _context.Pause.IsSome;

    public override void PauseRendering() => Paused(static pause => pause.Hold);

    public override void ResumeRendering() => Paused(static pause => pause.Resume);

    private void Paused(Func<(IO<Unit> Hold, IO<Unit> Resume), IO<Unit>> change, [CallerMemberName] string member = "")
        => ignore(Session.Run(_context.Pause.Traverse(change).As(), member));

    private bool Begin(Option<Size> quiet, [CallerMemberName] string member = "")
        => Session.Run(Calls.Of(() => Rhino.Render.RenderWindow.FromSessionId(RenderSessionId))
            .Bind(window => _context.Start(window, _source.WithCamera(camera => Opened(window, RenderFrame.Of(window), camera, quiet)))), member).IfFail(alternative: false);

    private IO<RenderWork> Opened(RenderWindow window, RenderFrame frame, CameraView camera, Option<Size> quiet)
        => from size in frame.Size
           from channels in ChannelPlan.Applied(frame, _engine.RenderChannels, _engine.InitialChannel, _engine.HostWireframe)
           from sized in IO.lift(camera.Sized(size))
           from view in use(IO.lift(sized.Info))
           from applied in IO.lift(() => window.SetView(view))
           from wired in when(_engine.HostWireframe, Calls.Accepted(() =>
               window.AddWireframeChannel(_source.Document, view.Viewport, size, new Rectangle(System.Drawing.Point.Empty, size)))).As()
           from feed in SceneFeed.Of(new FeedSource.Document(_source.Document, view), _engine.Feed)
           from world in feed.World
           from work in _engine.Open(new EngineStart(_source.Document, _source.Start, _preview, frame, sized, feed) {
               Quiet = quiet, Channels = channels, Report = report => _context.Report(frame, report),
           })
           select work;
}
