using System.Drawing;
using System.Runtime.CompilerServices;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;
using static Rhino.Render.RenderWindow;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderStart {
    private RenderStart(bool fastPreview) => FastPreview = fastPreview;

    public bool FastPreview { get; }

    public sealed record Full(bool FastPreview) : RenderStart(FastPreview);

    public sealed record Region(bool FastPreview, RhinoView View, Rectangle Rectangle, bool InWindow) : RenderStart(FastPreview);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ExecutionControl(Func<Guid, IO<bool>> ready) : PostEffectExecutionControl {
    public override bool ReadyToExecutePostEffect(Guid pep_id) => Session.Run(ready(pep_id), failed: false);
}

file sealed class AsyncContext : AsyncRenderContext {
    private readonly CancellationTokenSource _cancellation = new();
    private readonly Ref<Option<Owned<RenderWork>>> _works = Ref(Option<Owned<RenderWork>>.None);

    public Option<RenderWork> Work => _works.Value.Map(static owned => owned.Value);

    public IO<bool> Start(RenderWindow window, IO<RenderWork> open, LocalizeStringPair caption)
        => (from work in Products.Replace(_works, open).Scoped()
            from control in work.Ready.Traverse(ready => IO.lift(() => {
                ExecutionControl registered = new(ready);
                window.RegisterPostEffectExecutionControl(registered);
                return registered;
            })).As()
            from started in IO.lift(() => StartRenderThread(() => Rendered(window, work.Render, control, caption.Local), caption.English))
            select started)
        .Catch(error => Products.Each(Seq(IO.lift(StopRendering), Products.Clear(_works).Scoped())).Map(static _ => unit) >> IO.fail<bool>(error)).As();

    public override void StopRendering()
        => Session.Run(Products.Each(Seq(IO.lift(_cancellation.Cancel), IO.lift(JoinRenderThread), IO.lift(base.StopRendering))));

    protected override void Dispose(bool isDisposing)
        => Session.Run(Products.Each((isDisposing ? Seq(Products.Clear(_works).Scoped(), IO.lift(_cancellation.Dispose)) : Seq<IO<Unit>>())
            .Add(IO.lift(() => base.Dispose(isDisposing)))));

    private void Rendered(RenderWindow window, IO<Unit> render, Option<ExecutionControl> control, string caption) {
        RenderSuccessCode answer = Session.Operation(
            $"{nameof(RenderPipeline)}.{nameof(RenderPipeline.Render)}",
            IO.liftVAsync(_ => render.RunAsync(_cancellation.Token))
                .Catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(unit))
                .Map(static _ => RenderSuccessCode.Completed),
            RenderSuccessCode.Failed);
        Session.Run(Products.Each(Seq(IO.lift(() => window.SetProgress(caption, 1f)), IO.lift(() => window.EndAsyncRender(answer)))));
        control.Iter(GC.KeepAlive);
    }
}

file sealed class BatchPipeline : RenderPipeline {
    private readonly RhinoDoc _document;
    private readonly RunMode _mode;
    private readonly RenderEngine _engine;
    private readonly RenderStart _start;
    private readonly AsyncContext _context;

    public BatchPipeline(RhinoDoc doc, RunMode mode, RenderEngine engine, RenderStart start, AsyncContext context)
        : this(doc, mode, engine, start, context, context) { }

    private BatchPipeline(RhinoDoc doc, RunMode mode, RenderEngine engine, RenderStart start, AsyncContext context, AsyncRenderContext handed)
        : base(
            doc,
            mode,
            Session.PlugIn,
            start.Switch(doc, full: static (held, _) => RenderSize(held, fromRenderSources: true), region: static (_, region) => region.Rectangle.Size),
            engine.Caption.Local,
            engine.RenderChannels.Choose(static channel => Optional(channel as RenderChannel.Standard)).Fold(StandardChannels.None, static (channels, channel) => channels | channel.Channel),
            reuseRenderWindow: false,
            clearLastRendering: false,
            ref handed)
        => (_document, _mode, _engine, _start, _context) = (doc, mode, engine, start, context);

    protected override bool OnRenderBegin() => Begin(None);

    protected override bool OnRenderBeginQuiet(Size imageSize) => Begin(imageSize);

    protected override bool OnRenderWindowBegin(RhinoView view, Rectangle rectangle) => Begin(None);

    protected override void OnRenderEnd(RenderEndEventArgs e) => _context.StopRendering();

    protected override bool ContinueModal() => _context.RenderThread is { IsAlive: true };

    public override bool SupportsPause() => _context.Work.Exists(static work => work.Pause.IsSome);

    public override void PauseRendering() => Paused(static pause => pause.Hold);

    public override void ResumeRendering() => Paused(static pause => pause.Resume);

    protected override void Dispose(bool isDisposing)
        => Session.Run(Products.Each(isDisposing && _mode is RunMode.Scripted
            ? Seq(IO.lift(_context.Dispose), IO.lift(() => base.Dispose(isDisposing)))
            : Seq(IO.lift(() => base.Dispose(isDisposing)))));

    private void Paused(Func<RenderPause, IO<Unit>> change, [CallerMemberName] string member = "") => Session.Run(_context.Work.Bind(static work => work.Pause).Traverse(change).As(), member);

    private bool Begin(Option<Size> quiet, [CallerMemberName] string member = "")
        => Session.Run(
            IO.lift(() => Conversions.Required(FromSessionId(RenderSessionId))).Bind(window => _context.Start(
                window,
                from view in _start.Switch(
                    _document,
                    full: static (doc, _) => use(() => new RenderSourceView(doc)).Bind(static source => use(Products.Of(source.GetViewInfo))),
                    region: static (_, region) => use(() => new ViewInfo(region.View.ActiveViewport)))
                from feed in Scene(window, view)
                from work in _engine.Open(_start, quiet, window, feed)
                select work,
                _engine.Caption)),
            failed: false,
            member);

    private IO<DefinedChangeFeed> Scene(RenderWindow window, ViewInfo view)
        => from size in IO.lift(window.Size)
           from wired in when(_engine.HostWireframe, Products.Accepted(() => window.AddWireframeChannel(
               _document, view.Viewport, size, _start.Switch(size, full: static (whole, _) => new Rectangle(default, whole), region: static (_, region) => region.Rectangle)))).As()
           from added in RenderWindowScope.Borrow(window).AddRequested(_engine.RenderChannels, _engine.InitialChannel)
           from feed in DefinedChangeFeed.Of(_document, view, None, _engine.Queue, None)
           from built in feed.World
           select feed;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Batches {
    public static IO<Result> Render(RhinoDoc doc, RunMode mode, RenderEngine engine, RenderStart start)
        => (from pipeline in Products.Transfer(static () => new AsyncContext(), context => use(() => new BatchPipeline(doc, mode, engine, start, context)))
            from code in IO.lift(() => start.Switch(
                pipeline,
                full: static (session, _) => session.Render(),
                region: static (session, region) => session.RenderWindow(region.View, region.Rectangle, region.InWindow)))
            from result in IO.lift(Fin<Result> () => pipeline.CommandResult() switch {
                Result.Failure => Fault.Of(RhinoReason.Declined, RenderPipeline.LocalizeRenderReturnCode(code)),
                var ended => ended,
            })
            select result).Bracket();
}
