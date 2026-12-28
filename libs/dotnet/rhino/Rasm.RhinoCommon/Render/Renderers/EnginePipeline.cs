using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EnginePipeline : RenderPipeline {
    private sealed class EngineContext : AsyncRenderContext {
        private readonly Ref<Option<Owned<RenderLoop>>> _loops = Ref(Option<Owned<RenderLoop>>.None);
        private volatile bool _running;
        private volatile int _endingThread;

        internal bool Running => _running;

        internal void Pause(bool paused)
            => ignore(Session.Run(_loops.Value.Traverse(owned => owned.Value.Change((held, now) => held.With(held.Control with { Paused = paused }, now))).As()));

        internal IO<Unit> Start(IO<RenderOpening> open)
            => (from marked in IO.lift(() => ignore(_running = true))
                from started in Scopes.Replace(_loops, open.Bind(opening => RenderLoop.Started(opening with { Ended = outcome => Ended(opening.Window, outcome) }))).Scoped()
                select unit).Ensuring(result => when(result.IsFail, IO.lift(() => ignore(_running = false))));

        private IO<Unit> Ended(RenderWindow window, Fin<Unit> outcome)
            => IO.lift(() => {
                _endingThread = System.Environment.CurrentManagedThreadId;
                try {
                    return Finished(window, outcome.Match(
                        Succ: static _ => rhino_render_session_command.complete,
                        Fail: static error => error.Is(Errors.Cancelled) ? rhino_render_session_command.cancel : rhino_render_session_command.fail));
                } finally {
                    (_endingThread, _running) = (0, false);
                }
            });

        private static Fin<Unit> Finished(RenderWindow window, rhino_render_session_command ending)
            => Native.Available
                ? RenderSession.Command(window.SessionId, ending)
                : Try.lift(() => window.EndAsyncRender(ending is rhino_render_session_command.fail
                    ? RenderWindow.RenderSuccessCode.Failed : RenderWindow.RenderSuccessCode.Completed)).Run();

        public override void StopRendering()
            => ignore(Session.Run(IO.lift(base.StopRendering).Ensuring(unless(_endingThread == System.Environment.CurrentManagedThreadId, Scopes.Clear(_loops)).As())));

        protected override void Dispose(bool isDisposing)
            => ignore(Session.Run(when(isDisposing, IO.lift(StopRendering)).As().Ensuring(IO.lift(() => base.Dispose(isDisposing)))));
    }

    private readonly RenderSource _source;
    private readonly RenderEngine _engine;
    private readonly bool _preview;
    private readonly EngineContext _context;

    private EnginePipeline(PlugIn plugIn, RenderSource source, RenderEngine engine, RunMode mode, bool preview, EngineContext context, AsyncRenderContext handed)
        : base(source.Document, mode, plugIn, source.Crop.Map(static crop => crop.Extent).IfNone(() => RenderSize(source.Document, fromRenderSources: true)), engine.Caption.Local,
            engine.RenderChannels.Fold(Rhino.Render.RenderWindow.StandardChannels.None, static (channels, row) => row is RenderChannel.Standard channel ? channels | channel.Channel : channels),
            reuseRenderWindow: false, clearLastRendering: false, ref handed)
        => (_source, _engine, _preview, _context) = (source, engine, preview, context);

    internal static IO<Guid> Start(RhinoDoc doc, RenderEngine engine, Option<RenderCrop> crop, RunMode mode, bool preview)
        => from camera in crop.Traverse(held => CameraView.Read(doc, ViewportTarget.Of(held.View)).Bind(view => IO.lift(held.Placed(view)))).As()
           from session in Run(new RenderSource(doc, camera, crop), engine, mode, preview, IO.pure)
           select session;

    internal static IO<T> Run<T>(RenderSource source, RenderEngine engine, RunMode mode, bool preview, Func<Guid, IO<T>> finished)
        => (from plugIn in IO.lift(Session.PlugIn)
            from pipeline in Scopes.Acquired(
                Scopes.Transfer(static () => new EngineContext(), context => IO.lift(() => new EnginePipeline(plugIn, source, engine, mode, preview, context, context))).OnMainThread,
                opened => IO.lift(opened.Dispose).Ensuring(when(mode is RunMode.Scripted, IO.lift(opened._context.Dispose))).OnMainThread)
            from session in IO.lift(() => {
                engine.ConfirmationSeconds.Iter(seconds => pipeline.ConfirmationSeconds = seconds);
                RenderReturnCode code = source.Crop.Filter(static crop => crop.Output is not RegionOutput.Enlarged)
                    .Map(crop => pipeline.RenderWindow(crop.View, crop.Area, crop.Output is RegionOutput.Viewport)).IfNone(pipeline.Render);
                return pipeline.CommandResult().ToFin(LocalizeRenderReturnCode(code)).Map(_ => pipeline.RenderSessionId);
            }).OnMainThread
            from value in finished(session)
            select value).Bracket();

    protected override bool OnRenderBegin() => Begin(None);

    protected override bool OnRenderBeginQuiet(Size imageSize) => Begin(imageSize);

    protected override bool OnRenderWindowBegin(RhinoView view, Rectangle rectangle) => Begin(None);

    protected override void OnRenderEnd(RenderEndEventArgs e) => _context.StopRendering();

    protected override bool ContinueModal() => _context.Running;

    public override bool SupportsPause() => true;

    public override void PauseRendering() => _context.Pause(paused: true);

    public override void ResumeRendering() => _context.Pause(paused: false);

    private bool Begin(Option<Size> quiet, [CallerMemberName] string member = "")
        => Session.Run(Calls.Of(() => Rhino.Render.RenderWindow.FromSessionId(RenderSessionId))
            .Bind(window => _source.WithCamera(camera => _context.Start(Opened(window, camera, quiet)))), member).IsSucc;

    private IO<RenderOpening> Opened(RenderWindow window, CameraView camera, Option<Size> quiet)
        => from sized in IO.lift(camera.Sized(window.Size()))
           from view in use(IO.lift(sized.Info))
           from shown in Viewport
           from applied in IO.lift(() => {
               view.Viewport.Id = shown;
               window.SetView(view);
           })
           from wired in when(_engine.HostWireframe, Calls.Accepted(() =>
               window.AddWireframeChannel(_source.Document, view.Viewport, sized.Pixels, new Rectangle(System.Drawing.Point.Empty, sized.Pixels)))).As()
           let frame = RenderFrame.Of(window)
           select new RenderOpening(_engine, _source.Document, new RenderTarget.Window(_preview) {
               Region = _source.Crop.Map(static crop => crop.Output), Quiet = quiet, Previous = _source.Previous,
           }, window, view, sized) {
               Shown = progress => frame.Progress(progress.Status.IfNone(_engine.Caption.Local), (float)progress.Share.IfNone(0d)),
           };

    private IO<Guid> Viewport
        => _source.Crop.Match(
            Some: static crop => IO.lift(() => crop.View.ActiveViewportID),
            None: () => (from source in use(() => new RenderSourceView(_source.Document))
                         from view in use(Calls.Of(source.GetViewInfo))
                         select view.Viewport.Id).Bracket());
}
