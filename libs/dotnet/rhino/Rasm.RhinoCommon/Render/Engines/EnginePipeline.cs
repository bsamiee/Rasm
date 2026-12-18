using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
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

    private sealed class EngineContext : AsyncRenderContext {
        private readonly CancellationTokenSource _cancellation = new();
        private readonly Ref<Option<Owned<RenderWork>>> _works = Ref(Option<Owned<RenderWork>>.None);

        public Option<RenderWork> Work => _works.Value.Map(static owned => owned.Value);

        public IO<bool> Start(RenderWindow window, IO<RenderWork> open, LocalizeStringPair caption)
            => (from work in Scopes.Replace(_works, open).Scoped()
                from control in work.Ready.Traverse(ready => IO.lift(() => new ExecutionControl(ready))
                    .Bind(registered => IO.lift(() => window.RegisterPostEffectExecutionControl(registered)).Map(_ => registered))).As()
                from started in IO.lift(() => StartRenderThread(() => Rendered(window, work.Render, control, caption.Local), caption.English))
                select started)
            .Catch(error => Calls.Each(Seq(IO.lift(StopRendering), Scopes.Clear(_works).Scoped())).Map(static _ => unit) >> IO.fail<bool>(error)).As();

        public override void StopRendering() => ignore(Session.Run(Calls.Each(Seq(IO.lift(_cancellation.Cancel), IO.lift(JoinRenderThread), IO.lift(base.StopRendering)))));

        protected override void Dispose(bool isDisposing)
            => ignore(Session.Run(Calls.Each((isDisposing ? Seq(Scopes.Clear(_works).Scoped(), IO.lift(_cancellation.Dispose)) : Seq<IO<Unit>>())
                .Add(IO.lift(() => base.Dispose(isDisposing))))));

        private Unit Rendered(RenderWindow window, IO<Unit> render, Option<ExecutionControl> control, string caption)
            => ignore(Session.Run(
                from answer in IO.liftVAsync(() => render.RunAsync(_cancellation.Token)).Map(static _ => Rhino.Render.RenderWindow.RenderSuccessCode.Completed)
                    | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Rhino.Render.RenderWindow.RenderSuccessCode.Completed))
                    | @catch(error => IO.lift(() => Session.Failed(error, caption)).Map(static _ => Rhino.Render.RenderWindow.RenderSuccessCode.Failed))
                from ended in Calls.Each(Seq(IO.lift(() => window.SetProgress(caption, 1f)), IO.lift(() => window.EndAsyncRender(answer))))
                from kept in IO.lift(() => control.Iter(GC.KeepAlive))
                select unit));
    }

    // --- [STATE]

    private sealed record Region(ViewportRef Port, Rectangle Area, RegionOutput Output);

    private readonly RhinoDoc _document;
    private readonly RenderEngine _engine;
    private readonly RenderStart _start;
    private readonly bool _preview;
    private readonly Option<Region> _region;
    private readonly EngineContext _context;

    private EnginePipeline(
        RhinoDoc doc, PlugIn plugIn, RunMode mode, RenderEngine engine, RenderStart start, bool preview,
        Option<Region> region, Size size, EngineContext context)
        : this(doc, plugIn, mode, engine, start, preview, region, size, context, context) { }

    private EnginePipeline(
        RhinoDoc doc, PlugIn plugIn, RunMode mode, RenderEngine engine, RenderStart start, bool preview,
        Option<Region> region, Size size, EngineContext context, AsyncRenderContext handed)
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
            ref handed) => (_document, _engine, _start, _preview, _region, _context) = (doc, engine, start, preview, region, context);

    // --- [RENDERS]

    internal static IO<Guid> Start(RhinoDoc doc, RenderEngine engine, RenderStart start, RunMode mode, bool preview)
        => start switch {
            RenderStart.Full => Started(doc, engine, start, mode, preview, None),
            RenderStart.Region region => region.Framed(doc, (port, area) =>
                IO.lift(area).Bind(rectangle => Started(doc, engine, start, mode, preview, Some(new Region(port, rectangle, region.Output))))),
        };

    private static IO<Guid> Started(RhinoDoc doc, RenderEngine engine, RenderStart start, RunMode mode, bool preview, Option<Region> region)
        => (from plugIn in IO.lift(Session.PlugIn)
            from context in Scopes.Acquired(IO.lift(static () => new EngineContext()), context => when(mode is RunMode.Scripted, IO.lift(context.Dispose)).As())
            from pipeline in use(() => new EnginePipeline(doc, plugIn, mode, engine, start, preview, region, Sized(doc, region), context))
            from confirmed in engine.ConfirmationSeconds.Traverse(seconds => IO.lift(() => ignore(pipeline.ConfirmationSeconds = seconds))).As()
            from code in IO.lift(() => region
                .Map(held => held.Output is RegionOutput.Enlarged ? pipeline.Render() : pipeline.RenderWindow(held.Port.View, held.Area, held.Output is RegionOutput.Viewport))
                .IfNone(pipeline.Render))
            from ended in IO.lift(pipeline.CommandResult().ToFin(LocalizeRenderReturnCode(code)))
            select pipeline.RenderSessionId).Bracket();

    internal static IO<Unit> Requested(RenderFrame frame, Seq<RenderChannel> own, Option<RenderChannel> initial)
        => frame.Channels.Bind(channels => frame.Add(toSeq(RenderChannel.Standards.Map(static RenderChannel (standard) => standard).Concat(in own)
            .Filter(channel => channels.Requested.Exists(id => id == channel.Id) || initial.Exists(output => output.Id == channel.Id))
            .DistinctBy(static channel => channel.Id))));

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
        => from size in frame.Size
           from added in Requested(frame, _engine.RenderChannels, _engine.InitialChannel)
           from view in _region.Match(
               Some: held => use(() => new ViewInfo(held.Port.Viewport)),
               None: () => use(() => new RenderSourceView(_document)).Bind(static source => use(Calls.Of(source.GetViewInfo))))
           from wired in when(_engine.HostWireframe, Calls.Accepted(() =>
               window.AddWireframeChannel(_document, view.Viewport, size, _region.Map(static held => held.Area).IfNone(new Rectangle(System.Drawing.Point.Empty, size))))).As()
           from feed in SceneFeed.Of(new FeedSource.Document(_document, view), _engine.Feed)
           from world in feed.World
           from camera in Source.Read(_document)
           from sized in IO.lift(Narrowed(camera).Sized(size))
           from work in _engine.Open(new EngineStart(_document, _start, _preview, frame, sized, feed) { Quiet = quiet })
           select work;

    private CameraSource Source
        => _start switch {
            RenderStart.Full => new CameraSource.Rendered(),
            RenderStart.Region { Viewport: var target } => new CameraSource.Port(target),
        };

    private CameraView Narrowed(CameraView camera)
        => _region.Filter(static held => held.Output is RegionOutput.Enlarged)
            .Map(static held => (Extent: held.Port.Viewport.Size, held.Area))
            .Filter(static held => held.Extent is { Width: > 0, Height: > 0 })
            .Map(held => camera with {
                Window = camera.Window with {
                    Left = camera.Window.Left + (camera.Window.Right - camera.Window.Left) * held.Area.Left / held.Extent.Width,
                    Right = camera.Window.Left + (camera.Window.Right - camera.Window.Left) * held.Area.Right / held.Extent.Width,
                    Top = camera.Window.Top - (camera.Window.Top - camera.Window.Bottom) * held.Area.Top / held.Extent.Height,
                    Bottom = camera.Window.Top - (camera.Window.Top - camera.Window.Bottom) * held.Area.Bottom / held.Extent.Height,
                },
            })
            .IfNone(camera);
}
