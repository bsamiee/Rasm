using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Hosting;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ShownInterface<TState> : IDisposable where TState : notnull {

    // --- [STATE]

    private readonly ViewportArea _area;
    private readonly Atom<int> _followers = Atom(0);
    private EnvIO? _scope;

    private ShownInterface(InterfaceSession<TState> session,
        ShownWidget model, InterfaceControl control, ViewportArea area, DockedPane dock, EnvIO scope)
        => (Session, Model, Control, _area, Dock, _scope) = (session, model, control, area, dock, scope);

    internal DockedPane Dock { get; }

    public InterfaceSession<TState> Session { get; }

    public ShownWidget Model { get; }

    public InterfaceControl Control { get; }

    // --- [LIFETIME]

    internal static IO<ShownInterface<TState>> Opened(RhinoInterface<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => Scopes.Transfer(() => EnvIO.New(token: CancellationToken.None),
            scope => IO.lift(() => Acquired(declared, doc, state, panel).RunSafe(scope)));

    internal IO<Unit> Followed
        => Scopes.Acquired(_followers.SwapIO(static count => count + 1), _ =>
            _followers.SwapIO(static count => count - 1).Bind(left => when(left is 0, IO.lift(Dispose)).As()).OnMainThread).Map(static _ => unit);

    public void Dispose() => Interlocked.Exchange(ref _scope, value: null)?.Dispose();

    private static IO<ShownInterface<TState>> Acquired(RhinoInterface<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => from control in use(() => new InterfaceControl(declared.Clock, ViewportPaneHost.InterceptsKey(doc)))
           from hover in atomIO(Option<Key>.None)
           from theme in atomIO(Option<SolvedTheme>.None)
           from controls in atomIO(HashMap<(Key Pane, Key Control), SKRect>())
           from view in atomIO(Option<SessionView>.None)
           from opened in atomIO(Option<ViewportPaneHost>.None)
           from model in new WidgetDefinition<TState>(declared.Model)
               .Show(new WidgetSource<TState>.State(state, new WidgetHost.Overlay { Document = Some(doc), Viewports = Some(declared.Viewports) }) {
                   Hovered = hover,
                   Theme = theme,
                   Session = view,
                   Controls = controls,
               })
           from area in use(ViewportArea.Open(doc, control.Host, declared.Viewports, model.Targets, model.Tones,
               signal => opened.ValueIO.Bind(held => held.Map(pane => pane.Sent(signal)).IfNone(() => IO.pure(value: false)))))
           from host in use(() => new ViewportPaneHost(control.Host, doc, area) { PointerDepth = declared.PointerDepth })
           from appearance in host.Appearance
           from store in use(Store.Open(state, appearance.Format))
           from preference in declared.Layout
           from dock in DockedPane.Joined(doc, panel, preference)
           from session in use(declared.Interface.Open(host, store, dock.Layout, declared.Clock))
           from seated in opened.SwapIO(_ => Some(host))
           let refresh =
               from mount in session.Mounted
               from next in session.Shown
               let current = new SessionView(mount.Stage, next.Layout.Panel, next.Layout.Tool, next.Hidden) { Spot = next.Spot }
               let positions = host.Positions(mount.Stage)
               from positioned in controls.SwapMaybeIO(prior => Conversions.Present(prior != positions, positions))
               let placed = view.Value.Exists(previous => previous.Panel != current.Panel)
               from themed in theme.SwapMaybeIO(prior => Conversions.Present(!prior.Exists(solved => ReferenceEquals(solved, mount.Theme)), Some(mount.Theme)))
               from viewed in view.SwapMaybeIO(prior => Conversions.Present(prior != Some(current), Some(current)))
               from highlighted in hover.SwapMaybeIO(prior => Conversions.Present(prior != next.Hovered, next.Hovered))
               from applied in when(placed, dock.Apply(current.Panel)).As()
               select unit
           from synced in refresh
           from mounted in IO.lift(() => ignore(host.Refreshed = refresh))
           from captured in CapturedPanes.Drawn(doc, declared.Viewports, session.Mounted, area)
           from shown in HostEvent.Of(hover).Within(next => session.Shown.Bind(held => when(held.Hovered != next, session.Show(prior => prior with { Hovered = next })).As()))
           let sized = session.Mounted.Bind(mount => IO.lift(() => mount.Panes
               .Find(static pane => pane.Plane == PanePlane.Docked)
               .Bind(pane => mount.Preferred(pane.Pane, SKSize.Empty))
               .Map(least => new Eto.Drawing.Size((int)MathF.Ceiling(least.Width), (int)MathF.Ceiling(least.Height)))
               .Filter(size => size != control.MinimumSize)
               .Iter(size => control.MinimumSize = size)))
           from measured in sized
           from resized in HostEvent.Of<EventArgs>(handler => control.SizeChanged += handler, handler => control.SizeChanged -= handler).Within(_ => sized)
           from changed in HostEvent.Of(session.Changed).Within(_ => refresh >> sized)
           from scope in IO.env
           let shownInterface = new ShownInterface<TState>(session, model, control, area, dock, scope)
           from registered in when(panel.IsSome, declared.Register(doc, shownInterface)
               >> DocumentEvents.Closing.In(doc).Within(_ => IO.lift(shownInterface.Dispose))).As()
           select shownInterface;

    // --- [PICTURES]

    public IO<SKImage> Picture(ViewCaptureSettings settings)
        => (from captured in use(IO.lift(() => Optional(ViewCapture.CaptureToBitmap(settings)).ToFin(Fault.Of(RhinoReason.Missing, settings))))
            from seat in IO.lift(() => Optional(settings.GetViewport()).Bind(static viewport => Optional(viewport.ParentView)).Bind(_area.Region)
                .Filter(static held => held.Frame.Width > 0f)
                .ToFin(Fault.Of(RhinoReason.Missing, settings)))
            from behind in use(IO.lift(() => Icons.Pixels(captured)))
            from picture in Session.Picture(Some(seat.Key), captured.Width / seat.Frame.Width, Some(behind))
            select picture).Bracket().OnMainThread;
}
