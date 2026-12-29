using Eto.Drawing;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Hosting;
using Rasm.Skia.Sessions;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ShownInterface<TState> : IDisposable where TState : notnull {
    private readonly ViewportArea _area;
    private readonly Atom<int> _followers = Atom(0);
    private EnvIO? _scope;

    private ShownInterface(InterfaceSession<TState> session,
        ShownWidget model, InterfaceControl control, ViewportArea area, DockedPane dock, EnvIO scope) => (Session, Model, Control, _area, Dock, _scope) = (session, model, control, area, dock, scope);

    internal DockedPane Dock { get; }

    public InterfaceSession<TState> Session { get; }

    public ShownWidget Model { get; }

    public InterfaceControl Control { get; }

    internal static IO<ShownInterface<TState>> Opened(PanelDefinition<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => Scopes.Transfer(() => EnvIO.New(token: CancellationToken.None), scope => Acquired(declared, doc, state, panel).Scoped(scope));

    internal IO<Unit> Followed
        => Scopes.Acquired(_followers.SwapIO(static count => count + 1), _ =>
            _followers.SwapIO(static count => count - 1).Bind(left => when(left is 0, IO.lift(Dispose)).As()).OnMainThread).Map(static _ => unit);

    private static IO<ShownInterface<TState>> Acquired(PanelDefinition<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => from control in use(() => new InterfaceControl(declared.Clock, ViewportPaneHost.InterceptsKey(doc)))
           from view in atomIO(Option<PanelView>.None)
           from store in use(state.Open(RhinoQuantities.Of(doc)))
           from model in new WidgetDefinition<TState>(declared.Model) { Clock = declared.Clock, InViewport = declared.InViewport }
               .Show(new WidgetSource<TState>.State(state, new WidgetHost.Overlay { Document = Some(doc) }.Where(view => declared.Viewports(view.View))) {
                   Drafted = draft => declared.Drafted(doc, draft),
                   Panel = view,
               }, store)
           from area in use(ViewportArea.Open(doc, control.Host, declared.Viewports, model.Targets,
               state.Read.Map(targets => targets.Bind(declared.Subjects).Filter(static box => box.IsValid).Strict()), model.Pictures))
           from host in use(ViewportPaneHost.Open(control.Host, doc, area, declared.PointerDepth))
           from drops in when(declared.Placed.IsSome || declared.Interface.Dropped.IsSome,
               host.Receive(doc, (transfer, target, point) => state.Read.Map(targets => targets.Head.Bind(current =>
                   declared.Placed.Bind(place => place(current, transfer, target, point))
                   || declared.Interface.Dropped.Bind(drop => drop(current, transfer).ToOption()))))).As()
           from dock in DockedPane.Joined(doc, panel, declared.Layout)
           from session in use(declared.Interface.Open(host, store, dock.Layout, declared.Clock))
           let refresh =
               from next in session.Observed
               let current = new PanelView(next.View, next.Theme, next.Hovered, host.Positions(next.View.Stage))
               let placed = view.Value.Exists(previous => previous.Session.Panel != current.Session.Panel)
               from viewed in view.SwapMaybeIO(prior => Conversions.Present(prior != Some(current), Some(current)))
               from applied in when(placed, dock.Apply(current.Session.Panel)).As()
               select unit
           from synced in refresh
           from mounted in IO.lift(() => ignore(host.Presented = refresh))
           from captured in area.Captured(session.Presented)
           from pointed in HostEvent.Of(model.Pointed.Changed).Signal(perTurn: true).Within(_ => model.Pointed.Read.Bind(session.PointScene))
           from seeded in model.Pointed.Read.Bind(session.PointScene)
           let sized = session.Presented
               .Bind(shown => shown.Panes.Find(static pane => pane.Plane == PanePlane.Docked).Match(
                   Some: pane => session.Preferred(pane.Key, SKSize.Empty),
                   None: static () => IO.pure(Option<SKSize>.None)))
               .Bind(least => IO.lift(() => least
                   .Map(static held => new Size((int)MathF.Ceiling(held.Width), (int)MathF.Ceiling(held.Height)))
                   .Filter(size => size != control.MinimumSize)
                   .Iter(size => control.MinimumSize = size)))
           from measured in sized
           from resized in HostEvent.Of<EventArgs>(handler => control.SizeChanged += handler, handler => control.SizeChanged -= handler).Within(_ => sized)
           from changed in HostEvent.Of(session.Changed).Within(_ => refresh >> sized)
           from aimed in HostEvent.Of(state.Changed).Signal(perTurn: true).Within(_ => area.Aimed)
           from scope in IO.env
           let shownInterface = new ShownInterface<TState>(session, model, control, area, dock, scope)
           from registered in when(panel.IsSome, declared.Register(doc)
               >> DocumentEvents.Closing.In(doc).Within(_ => IO.lift(shownInterface.Dispose))).As()
           from observed in when(panel.IsSome, declared.Observe(doc, new(view.ValueIO.Map(static held => held.Map(static shown => shown.Session)),
               HostEvent.Of(view).Distinct(static _ => unit, static held => held.Map(static shown => shown.Session)).Signal().Feed))).As()
           select shownInterface;

    public IO<Unit> Arrange(Func<SessionLayout, SessionLayout> change) => (_area.Aimed >> Dock.Change(change)).OnMainThread;

    public IO<SKImage> Picture(ViewCaptureSettings settings)
        => (from captured in use(IO.lift(() => _area.Capture(settings).ToFin(Fault.Of(RhinoReason.Missing, settings))))
            from region in IO.lift(() => Optional(settings.GetViewport()).Bind(static viewport => Optional(viewport.ParentView)).Bind(_area.Region)
                .Filter(static held => held.Frame.Width > 0f)
                .ToFin(Fault.Of(RhinoReason.Missing, settings)))
            from behind in use(BitmapImages.Of(captured))
            from still in Session.Renderer(Some(region.Key))
            from picture in (still with { Behind = Some(behind) }).Image(scale: captured.Width / region.Frame.Width)
            select picture).Bracket().OnMainThread;

    public void Dispose() => Interlocked.Exchange(ref _scope, value: null)?.Dispose();
}
