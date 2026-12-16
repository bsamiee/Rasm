using System.Drawing.Imaging;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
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
    private readonly EnvIO _scope;

    private ShownInterface(InterfaceSession<TState> session, ShownWidget model, InterfaceControl control, ViewportArea area, EnvIO scope)
        => (Session, Model, Control, _area, _scope) = (session, model, control, area, scope);

    internal static Atom<HashMap<(Type Identity, uint Document), ShownInterface<TState>>> Held { get; } = Atom(HashMap<(Type Identity, uint Document), ShownInterface<TState>>());

    public InterfaceSession<TState> Session { get; }

    public ShownWidget Model { get; }

    public InterfaceControl Control { get; }

    // --- [LIFETIME]

    internal static IO<ShownInterface<TState>> Opened(RhinoInterface<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => IO.lift(static () => EnvIO.New(token: CancellationToken.None)).Bind(scope => IO.lift(() => Acquired(declared, doc, state, panel).RunSafe(scope))
            .Catch(static _ => true, error => IO.lift(scope.Dispose).Bind(_ => IO.fail<ShownInterface<TState>>(error))));

    public void Dispose() => ignore(Held.SwapIO(held => held.Filter(shown => !ReferenceEquals(shown, this))).Bind(_ => IO.lift(_scope.Dispose)).RunSafe());

    private static IO<ShownInterface<TState>> Acquired(RhinoInterface<TState> declared, RhinoDoc doc, StateSource<TState> state, Option<HostPanel> panel)
        => from control in use(() => new InterfaceControl(declared.Clock))
           from hover in atomIO(Option<Key>.None)
           from theme in atomIO(Option<SolvedTheme>.None)
           from opened in atomIO(Option<ViewportPaneHost>.None)
           from model in new WidgetDefinition<TState>(declared.Model).Show(new WidgetSource<TState>.State(state, new Residence.Overlay { Document = Some(doc), Viewports = Some(declared.Viewports) }) {
               Hovered = hover,
               Theme = theme,
           })
           from area in use(ViewportArea.Open(doc, control.Host, declared.Viewports, model.Targets, signal => opened.ValueIO.Bind(held => held.Map(pane => pane.Sent(signal)).IfNone(() => IO.pure(value: false)))))
           from host in use(() => new ViewportPaneHost(control.Host, doc, area))
           from appearance in host.Appearance
           from store in use(Store.Open(state, appearance.Format))
           from layout in declared.Layout
           from session in use(InterfaceSession.Open(host, store, layout, declared.Interface, declared.Clock))
           from seated in opened.SwapIO(_ => Some(host))
           let solved = session.Mounted.Bind(mount => theme.SwapIO(_ => Some(mount.Theme))).Map(static _ => unit)
           from themed in solved
           from rethemed in RhinoAppearance.Changed.Within(_ => solved)
           from docked in panel.Traverse(held => DockedPane.Joined(held, doc, session, layout)).As()
           from pointed in ViewportPointer.Follow(doc, host, area, declared.PointerDepth)
           from captured in CapturedPanes.Drawn(doc, declared.Viewports, session.Mounted, area)
           from hovered in HostEvent.Of(session.Changed).Within(next => IO.lift(() => ignore(hover.SwapMaybe(held => Some(next.Hovered).Filter(hovered => hovered != held)))))
           from shown in HostEvent.Of(hover).Within(next => session.Shown.Bind(held => when(held.Hovered != next, session.Show(prior => prior with { Hovered = next })).As()))
           from sized in (HostEvent.Of(session.Changed).Signal + HostEvent.Of<EventArgs>(handler => control.SizeChanged += handler, handler => control.SizeChanged -= handler).Signal)
               .Within(_ => session.Mounted.Bind(mount => IO.lift(() => mount.Panes
                   .Find(static pane => pane.Plane == PanePlane.Docked)
                   .Bind(pane => mount.Preferred(pane.Pane, SKSize.Empty))
                   .Iter(least => control.MinimumSize = new Eto.Drawing.Size((int)MathF.Ceiling(least.Width), (int)MathF.Ceiling(least.Height))))))
           from scope in IO.env
           select new ShownInterface<TState>(session, model, control, area, scope);

    // --- [PICTURES]

    public IO<SKImage> Picture(ViewCaptureSettings settings)
        => (from captured in use(IO.lift(() => Optional(ViewCapture.CaptureToBitmap(settings)).ToFin(Fault.Of(RhinoReason.Missing, settings))))
            from seat in IO.lift(() => Optional(settings.GetViewport()).Bind(static viewport => Optional(viewport.ParentView)).Bind(_area.Of).Bind(_area.Region)
                .Filter(static held => held.Region.Frame.Width > 0f)
                .ToFin(Fault.Of(RhinoReason.Missing, settings)))
            from behind in use(IO.lift(() => Imaged(captured)))
            from picture in Session.Picture(Some(seat.Region.Key), captured.Width / seat.Region.Frame.Width, Some(behind))
            select picture).Bracket();

    private static Fin<SKImage> Imaged(System.Drawing.Bitmap bitmap) {
        BitmapData rows = bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
        Option<SKImage> image = Optional(SKImage.FromPixelCopy(new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul), rows.Scan0, rows.Stride));
        bitmap.UnlockBits(rows);
        return image.ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size));
    }
}
