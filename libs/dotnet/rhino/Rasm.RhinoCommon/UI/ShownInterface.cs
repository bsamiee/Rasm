using Eto.Drawing;
using Rasm.Editing;
using Rasm.Eto;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Hosting;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using static Rasm.Editing.Store;

namespace Rasm.RhinoCommon.UI;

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
           from hover in atomIO(Option<Key>.None)
           from sceneHover in atomIO(Option<Key>.None)
           from theme in atomIO(Option<SolvedTheme>.None)
           from controls in atomIO(HashMap<(Key Pane, Key Control), SKRect>())
           from view in atomIO(Option<SessionView>.None)
           from opened in atomIO(Option<ViewportPaneHost>.None)
           from store in Scoped(state, RhinoQuantities.Of(doc))
           from model in new WidgetDefinition<TState>(declared.Model) { Clock = declared.Clock, Requirements = declared.ModelRequirements }
               .Shown(new WidgetSource<TState>.State(state, new WidgetHost.Overlay { Document = Some(doc) }.Where(view => declared.Viewports(view.View))) {
                   Drafted = declared.Drafted.Map<Func<Option<(Option<HashSet<Key>> Selection, TState Value)>, IO<Unit>>>(draft => held => draft(doc, held)),
                   Hovered = hover,
                   SceneHover = sceneHover,
                   Theme = theme,
                   Session = view,
                   Controls = controls,
               }, doc, store)
           from area in use(ViewportArea.Open(doc, control.Host, declared.Viewports, model.Targets,
               state.Read.Map(targets => targets.Bind(declared.Subjects).Filter(static box => box.IsValid).Strict()), model.Pictures,
               signal => opened.ValueIO.Bind(held => held.Map(pane => pane.Sent(signal)).IfNone(() => IO.pure(value: false)))))
           from host in use(() => new ViewportPaneHost(control.Host, doc, area) { PointerDepth = declared.PointerDepth })
           from preference in declared.Layout
           from dock in DockedPane.Joined(doc, panel, preference)
           from session in use(declared.Interface.Open(host, store, dock.Layout, declared.Clock))
           from seated in opened.SwapIO(_ => Some(host))
           let refresh =
               from next in session.Observed
               let current = next.View
               let positions = host.Positions(current.Stage)
               from positioned in controls.SwapMaybeIO(prior => Conversions.Present(prior != positions, positions))
               let placed = view.Value.Exists(previous => previous.Panel != current.Panel)
               from themed in theme.SwapMaybeIO(prior => Conversions.Present(!prior.Exists(solved => ReferenceEquals(solved, next.Theme)), Some(next.Theme)))
               from viewed in view.SwapMaybeIO(prior => Conversions.Present(prior != Some(current), Some(current)))
               from highlighted in hover.SwapMaybeIO(prior => Conversions.Present(prior != next.Hovered, next.Hovered))
               from applied in when(placed, dock.Apply(current.Panel)).As()
               select unit
           from synced in refresh
           from mounted in IO.lift(() => ignore(host.Refreshed = refresh))
           from captured in area.Captured(session.Mounted)
           from pointed in HostEvent.Of(sceneHover).Signal().PerTurn().Within(_ => sceneHover.ValueIO.Bind(session.PointScene))
           from seeded in sceneHover.ValueIO.Bind(session.PointScene)
           let sized = session.Mounted.Bind(mount => IO.lift(() => mount.Panes
               .Find(static pane => pane.Plane == PanePlane.Docked)
               .Bind(pane => mount.Preferred(pane.Pane, SKSize.Empty))
               .Map(least => new Size((int)MathF.Ceiling(least.Width), (int)MathF.Ceiling(least.Height)))
               .Filter(size => size != control.MinimumSize)
               .Iter(size => control.MinimumSize = size)))
           from measured in sized
           from resized in HostEvent.Of<EventArgs>(handler => control.SizeChanged += handler, handler => control.SizeChanged -= handler).Within(_ => sized)
           from changed in HostEvent.Of(session.Changed).Within(_ => refresh >> sized)
           from aimed in HostEvent.Of(state.Changed).PerTurn().Within(_ => area.Aimed)
           from scope in IO.env
           let shownInterface = new ShownInterface<TState>(session, model, control, area, dock, scope)
           from registered in when(panel.IsSome, declared.Register(doc)
               >> DocumentEvents.Closing.In(doc).Within(_ => IO.lift(shownInterface.Dispose))).As()
           from observed in when(panel.IsSome, declared.Observe(doc, new(view.ValueIO, HostEvent.Of(view).Signal().Feed))).As()
           select shownInterface;

    public IO<Unit> Arrange(Func<SessionLayout, SessionLayout> change) => (_area.Aimed >> Dock.Change(change)).OnMainThread;

    public IO<SKImage> Picture(ViewCaptureSettings settings)
        => (from captured in use(IO.lift(() => Optional(ViewCapture.CaptureToBitmap(settings)).ToFin(Fault.Of(RhinoReason.Missing, settings))))
            from seat in IO.lift(() => Optional(settings.GetViewport()).Bind(static viewport => Optional(viewport.ParentView)).Bind(_area.Region)
                .Filter(static held => held.Frame.Width > 0f)
                .ToFin(Fault.Of(RhinoReason.Missing, settings)))
            from behind in use(BitmapImages.Of(captured))
            from picture in Session.Picture(Some(seat.Key), captured.Width / seat.Frame.Width, Some(behind))
            select picture).Bracket().OnMainThread;

    public void Dispose() => Interlocked.Exchange(ref _scope, value: null)?.Dispose();
}
