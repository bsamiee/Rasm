using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Interactions;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CanvasPaneHost(OverlayHost docked, Canvas canvas, Document document, Func<Document, HashMap<Key, Guid>> targets, FontCatalog fonts) : IPaneHost {
    private static readonly Key s_region = new Key.Named(nameof(Canvas));

    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Ref<Option<Stage>> _staged = Ref(Option<Stage>.None);
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);

    private bool OwnsDocument => ReferenceEquals(canvas.Document, document);
    private Responses? Interaction => canvas.FocusObject is (PanInteraction or ZoomInteraction) and { Responder: var responder } ? responder : null;
    private Attachment<Responses> Gesture => field ??= new(responder =>
        HostEvent.Of(handler => responder.LostFocus += handler, handler => responder.LostFocus -= handler).Within(_ => Settled, Delivery.Posted));
    private IO<Unit> Settled => IO.lift(() => Interaction).Bind(active =>
        Gesture.Set(active) >> when(active is null, Stage.Bind(Answered)).As()).Scoped(Some(_scope));

    // --- [OPENING]

    internal static IO<Unit> Opened<TState>(Canvas canvas, Document document, Interface<TState> declaration, StateSource<TState> state, TimeProvider clock,
        Func<Document, HashMap<Key, Guid>> targets, Option<Key> layoutKey) where TState : notnull
        => Scopes.Retained(
           from control in Scopes.Acquired(IO.lift(() => new InterfaceControl(clock)))
           from fonts in CanvasAppearance.Fonts
           from host in Scopes.Acquired(IO.lift(() => new CanvasPaneHost(control.Host, canvas, document, targets, fonts)))
           from covered in host.Cover
           from layout in IO.lift(() => Layout(Pinned(declaration.InitialLayout), layoutKey))
           from session in declaration.Open(host, host.Bound(state), clock, layout)
           select (Session: session, Host: host), static shown => shown.Session.Close()).Bind(static shown => shown.Host.Watch);

    private static StateSource<SessionLayout> Layout(SessionLayout fallback, Option<Key> layoutKey)
        => (from key in layoutKey
            from node in SettingsNode.Current.ToOption()
            select Preference.Stored<SessionLayout>(node, key).Map(stored => Pinned(stored.IfNone(fallback)), static layout => Some(Pinned(layout))).State)
            .IfNone(() => StateSource.Held(fallback));

    private static SessionLayout Pinned(SessionLayout layout) => layout with { Panel = PanelState.Undocked };

    private StateSource<TState> Bound<TState>(StateSource<TState> source) where TState : notnull {
        IO<Unit> active = IO.lift(() => Fault.Unless(OwnsDocument, RhinoReason.Mismatched, document.Identity));
        return source with {
            Targets = (active >> source.Targets).OnMainThread,
            Locked = (active >> source.Locked).OnMainThread,
            Write = commit => (active >> source.Write(commit)).OnMainThread,
            Accept = (active >> source.Accept).OnMainThread,
        };
    }

    // --- [STAGE]

    public IO<Stage> Stage => docked.Stage.Map(Staged);

    public IO<HostAppearance> Appearance => docked.Appearance.Map(Appeared);

    private HostAppearance Appeared(HostAppearance platform) => CanvasAppearance.Of(platform with { Fonts = fonts }, canvas.Skin);

    private Stage Staged(Stage measured) {
        IMatrix projection = canvas.ContentToControl;
        ToneField beneath = CanvasAppearance.Beneath(canvas.Skin);
        Option<StageRegion> viewport = measured.Regions.Find(static region => region.Key == s_region);
        bool shown = OwnsDocument && canvas.Visible && canvas.ParentWindow is not { Visible: false } and not { WindowState: WindowState.Minimized };
        return measured with {
            Phase = shown ? measured.Phase : StagePhase.Hidden,
            Moving = shown && (measured.Moving || Interaction is not null),
            Targets = shown ? viewport.Map(region => toHashMap(targets(document).AsIterable().Choose(row =>
                from item in Optional(document.Objects.Find(row.Value))
                let control = projection.TransformPoint(item.Attributes.Pivot)
                let point = region.Frame.Location + new SKPoint(control.X, control.Y)
                where region.Frame.Contains(point)
                select (row.Key, point)))).IfNone(measured.Targets) : [],
            Regions = measured.Regions.Map(region => region with { Beneath = beneath }).Strict(),
        };
    }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => { _answer = answer; });

    private IO<Unit> Watch
        => from forwarded in docked.Listen(signal => signal switch {
            Stage measured => IO.lift(() => Staged(measured)).Bind(Answered).Map(static _ => false),
            _ when !OwnsDocument => IO.pure(value: false),
            HostAppearance platform => _answer(Appeared(platform)),
            InputEvent or NodaTime.Duration or Option<Spot> or null => _answer(signal),
        })
           let restage = Stage.Bind(Answered)
           let projection = HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler, handler => canvas.ProjectionChanged -= handler).Shared()
           from watched in (
               from appeared in CanvasAppearance.Watch(canvas).Within(_ => when(OwnsDocument,
                   Appearance.Bind(appearance => _answer(appearance)).Map(unit) >> restage).As())
               from modified in CanvasOperations.Changed(canvas, document).Within(_ => when(OwnsDocument, restage).As())
               from projected in projection.Within(_ => docked.Stage.Map(stage => Staged(stage with { Moving = true })).Bind(Answered))
               from settled in projection.Signal(perTurn: true).Within(_ => Settled)
               from held in Gesture.Set(Interaction)
               from resized in when(OperatingSystem.IsWindows(), Resized).As()
               select unit).Scoped(Some(_scope))
           from measured in restage
           select unit;

    private IO<Unit> Answered(Stage next)
        => when(OwnsDocument && _staged.Value != Some(next),
            _staged.Exchange(_ => Some(next)).Bind(last => Scopes.Restoring(_answer(next).Map(unit),
                _staged.Exchange(current => current == Some(next) ? last : current).Map(unit)))).As();

    private IO<Unit> Resized
        => (HostEvent.Of<EventArgs>(handler => canvas.SizeChanged += handler, handler => canvas.SizeChanged -= handler).Signal()
            + HostEvent.Of<EventArgs>(handler => canvas.Shown += handler, handler => canvas.Shown -= handler).Signal()).Signal(perTurn: true).Within(_ => Cover);

    private IO<Unit> Cover
        => IO.lift(() => OperatingSystem.IsWindows()
            ? Conversions.Required(canvas.ParentWindow, subject: nameof(canvas.ParentWindow)).Map(editor => new CoveredView(s_region, editor.NativeHandle) {
                Part = Placed(editor.RectangleFromScreen(canvas.RectangleToScreen(new RectangleF(canvas.Size)))),
            })
            : new CoveredView(s_region, canvas.NativeHandle)).Bind(covered => docked.Cover([covered]));

    private static SKRect Placed(RectangleF frame) => SKRect.Create(frame.X, frame.Y, frame.Width, frame.Height);

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => OwnsDocument ? next with {
            Panes = next.Panes.Map(static pane => pane with {
                Plane = pane.Plane == PanePlane.Framed ? PanePlane.Above : pane.Plane,
                Region = Some(s_region),
            }).Strict(),
        } : Presentation.Empty).Bind(docked.Present);

    public IO<Unit> Request(HostRequest request) => IO.lift(() => OwnsDocument).Bind(owned => when(owned, docked.Request(request)).As());

    public IO<T> Invoke<T>(IO<T> work) => docked.Invoke(work);

    // --- [CLEANUP]

    public void Dispose() => _scope.Dispose();
}
