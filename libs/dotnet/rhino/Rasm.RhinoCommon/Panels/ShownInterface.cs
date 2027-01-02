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
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ShownInterface<TState> : IDisposable where TState : notnull {
    private readonly ViewportArea _area;
    private readonly Atom<int> _followers = Atom(0);
    private EnvIO? _scope;

    public InterfaceSession<TState> Session { get; }
    public ShownWidget Model { get; }
    public InterfaceControl Control { get; }
    internal DockedPane Dock { get; }

    private ShownInterface(InterfaceSession<TState> session,
        ShownWidget model, InterfaceControl control, ViewportArea area, DockedPane dock, EnvIO scope) => (Session, Model, Control, _area, Dock, _scope) = (session, model, control, area, dock, scope);

    internal IO<Unit> Followed
        => Scopes.Acquired(_followers.SwapIO(static count => count + 1), _ =>
            _followers.SwapIO(static count => count - 1).Bind(left => when(left is 0, IO.lift(Dispose)).As()).OnMainThread).Map(static _ => unit);

    internal static IO<ShownInterface<TState>> Opened(PanelDefinition<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => IO.lift(static () => EnvIO.New(token: CancellationToken.None)).Transferring(scope =>
            Scopes.Retained(Acquired(declared, doc, state, panel, scope), static opened => opened.Shown.Session.Close())
                .Bind(opened => opened.Shown.Connected(declared, doc, panel, opened.Widget, opened.Host)).Scoped(scope), Scopes.Closed);

    private static IO<(ShownInterface<TState> Shown, WidgetSource<TState>.State Widget, ViewportPaneHost Host)> Acquired(
        PanelDefinition<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel, EnvIO scope)
        => from control in use(() => new InterfaceControl(declared.Clock, ViewportPaneHost.InterceptsKey(doc)))
           let widget = new WidgetSource<TState>.State(state, new WidgetHost.Overlay { Document = Some(doc) }.Where(view => declared.Viewports(view.View))) {
               Drafted = draft => declared.Drafted(doc, draft),
           }
           from store in Scopes.Retained(state.Open(RhinoQuantities.Of(doc)))
           from model in new WidgetDefinition<TState>(declared.Model) { Clock = declared.Clock, InViewport = declared.InViewport }.Show(widget, store)
           from area in use(ViewportArea.Open(doc, control.Host, declared.Viewports, model.Targets,
               state.Read.Map(targets => targets.Bind(declared.Subjects).Filter(static box => box.IsValid).Strict()), model.Pictures))
           from host in use(ViewportPaneHost.Open(control.Host, doc, area, declared.PointerDepth))
           from drops in when(declared.Placed.IsSome || declared.Interface.Dropped.IsSome,
               host.Receive(doc, (transfer, target, point) => state.Read.Map(targets => targets.Head.Bind(current =>
                   declared.Placed.Bind(place => place(current, transfer, target, point))
                   || declared.Interface.Dropped.Bind(drop => drop(current, transfer).ToOption()))))).As()
           from dock in DockedPane.Joined(doc, panel, declared.Layout)
           from session in declared.Interface.Open(host, store, dock.Layout, declared.Clock)
           select (new ShownInterface<TState>(session, model, control, area, dock, scope), widget, host);

    private IO<ShownInterface<TState>> Connected(PanelDefinition<TState> declared, RhinoDoc doc, Option<HostPanel> panel, WidgetSource<TState>.State widget, ViewportPaneHost host) {
        IO<Unit> refresh =
               from next in Session.Observed
               let current = new PanelView(next.View, next.Theme, next.Hovered, host.Positions(next.View.Stage))
               let placed = widget.Panel.Value.Exists(previous => previous.Session.Panel != current.Session.Panel)
               from viewed in widget.Panel.SwapMaybeIO(prior => Conversions.Present(prior != Some(current), Some(current)))
               from applied in when(placed, Dock.Apply(current.Session.Panel)).As()
               select unit;
        return from synced in refresh
               from mounted in IO.lift(() => ignore(host.Presented = refresh))
               from captured in _area.Captured(Session.Presented)
               from pointed in HostEvent.Of(Model.Pointed.Changed).Signal(perTurn: true).Within(_ => Model.Pointed.Read.Bind(Session.PointScene))
               from seeded in Model.Pointed.Read.Bind(Session.PointScene)
               let sized = Session.Presented
                   .Bind(shown => shown.Panes.Find(static pane => pane.Plane == PanePlane.Docked).Match(
                       Some: pane => Session.Preferred(pane.Key, SKSize.Empty),
                       None: static () => IO.pure(Option<SKSize>.None)))
                   .Bind(least => IO.lift(() => least
                       .Map(static held => new Size((int)MathF.Ceiling(held.Width), (int)MathF.Ceiling(held.Height)))
                       .Filter(size => size != Control.MinimumSize)
                       .Iter(size => Control.MinimumSize = size)))
               from measured in sized
               from resized in HostEvent.Of<EventArgs>(handler => Control.SizeChanged += handler, handler => Control.SizeChanged -= handler).Within(_ => sized)
               from changed in HostEvent.Of(Session.Changed).Within(_ => refresh >> sized)
               from aimed in HostEvent.Of(widget.Source.Changed).Signal(perTurn: true).Within(_ => _area.Aimed)
               from registered in when(panel.IsSome, declared.Register(doc)
                   >> DocumentEvents.Closing.In(doc).Within(_ => IO.lift(Dispose))).As()
               from observed in when(panel.IsSome, declared.Observe(doc, new(widget.Panel.ValueIO.Map(static held => held.Map(static shown => shown.Session)),
                   HostEvent.Of(widget.Panel).Distinct(static _ => unit, static held => held.Map(static shown => shown.Session)).Signal().Feed))).As()
               select this;
    }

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

    internal IO<Unit> Close()
        => IO.lift(() => Interlocked.Exchange(ref _scope, value: null)).Bind(scope => scope is null ? unitIO : Scopes.Closed(scope));

    public void Dispose() => Scopes.Close(Interlocked.Exchange(ref _scope, value: null));
}
