using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Interactions;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Eto;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CanvasPaneHost(IOverlayHost docked, Canvas canvas, Document document, Func<Document, HashMap<Key, Guid>> targets, FontCollection fonts) : IPaneHost {
    private static readonly Key s_region = new Key.Named(nameof(Canvas));
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Ref<Option<Owned<Unit>>> _motion = Ref(Option<Owned<Unit>>.None);
    private readonly Ref<Option<Stage>> _staged = Ref(Option<Stage>.None);
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private bool OwnsDocument => ReferenceEquals(canvas.Document, document);
    private bool Interacting => canvas.FocusObject is PanInteraction or ZoomInteraction;
    private bool Moving => _motion.Value.IsSome || Interacting;

    // --- [OPENING]

    internal static IO<Unit> Opened<TState>(Canvas canvas, Document document, Interface<TState> declaration, StateSource<TState> state, TimeProvider clock,
        Func<Document, HashMap<Key, Guid>> targets, Option<Key> layoutKey) where TState : notnull
        => from control in Scopes.Acquired(IO.lift(() => new InterfaceControl(clock)))
           from fonts in Scopes.Acquired(IO.lift(CanvasAppearance.Typography))
           from host in Scopes.Acquired(IO.lift(() => new CanvasPaneHost(control.Host, canvas, document, targets, fonts)))
           from covered in host.Cover
           from appearance in host.Appearance
           from store in Scopes.Acquired(Editing.Store.Open(Bound(canvas, document, state), appearance.Format))
           from layout in IO.lift(() => Layout(Pinned(declaration.InitialLayout), layoutKey))
           from session in Scopes.Acquired(declaration.Open(host, store, layout, clock))
           from watched in host.Watch
           select unit;

    private static StateSource<SessionLayout> Layout(SessionLayout fallback, Option<Key> layoutKey)
        => (from key in layoutKey
            from node in SettingsNode.Current.ToOption()
            select Preference.Stored<SessionLayout>(node, key).Map(stored => Pinned(stored.IfNone(fallback)), static layout => Some(Pinned(layout))).State)
            .IfNone(() => StateSource.Held(fallback));

    private static SessionLayout Pinned(SessionLayout layout) => layout with { Panel = PanelState.Undocked };

    private static StateSource<TState> Bound<TState>(Canvas canvas, Document document, StateSource<TState> source) where TState : notnull {
        IO<Unit> active = IO.lift(() => Fault.Unless(ReferenceEquals(canvas.Document, document), RhinoReason.Mismatched, document.Identity));
        return source with {
            Targets = (active >> source.Targets).OnMainThread,
            Write = commit => (active >> source.Write(commit)).OnMainThread,
            Settlement = source.Settlement with { Accept = (active >> source.Settlement.Accept).OnMainThread },
        };
    }

    // --- [STAGE]

    public IO<Stage> Stage => docked.Stage.Map(Staged);

    public IO<HostAppearance> Appearance => docked.Appearance.Map(Appeared);

    private HostAppearance Appeared(HostAppearance platform) => CanvasAppearance.Of(platform with { Fonts = fonts }, canvas.Skin);

    private Stage Staged(Stage measured) {
        IMatrix projection = canvas.ContentToControl;
        Option<ToneField> beneath = CanvasAppearance.Beneath(canvas.Skin);
        Option<StageRegion> viewport = measured.Regions.Find(static region => region.Key == s_region);
        bool shown = OwnsDocument && canvas.Visible && canvas.ParentWindow is not { Visible: false } and not { WindowState: WindowState.Minimized };
        return measured with {
            Phase = shown ? measured.Phase : StagePhase.Hidden,
            Moving = shown && Moving,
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

    internal IO<Unit> Watch
        => from forwarded in docked.Listen(signal => signal switch {
            HostSignal.Staged staged => IO.lift(() => Staged(staged.Stage)).Bind(Answered).Map(static _ => false),
            HostSignal.Appeared appeared => OwnsDocument ? _answer(new HostSignal.Appeared(Appeared(appeared.Appearance))) : IO.pure(value: false),
            HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed => OwnsDocument ? _answer(signal) : IO.pure(value: false),
        })
           let restage = Stage.Bind(Answered)
           let settle = IO.lift(() => Interacting).Bind(held => unless(held, Scopes.Clear(_motion)
               >> IO.lift(() => _staged.Value.Exists(stage => stage.Moving != Moving)).Bind(changed => when(changed, restage).As())).As())
           let moved = IO.lift(() => _motion.Value.IsNone)
               .Bind(resting => when(resting, Scopes.Replace(_motion, MainLoop.Idle.Within(_ => settle)).Scoped(Some(_scope))).As()) >> restage
           from watched in (
               from appeared in CanvasAppearance.Watch(canvas).Within(_ => when(OwnsDocument,
                   Appearance.Bind(appearance => _answer(new HostSignal.Appeared(appearance))).Map(unit) >> restage).As())
               from modified in CanvasOperations.ModelChanged(canvas, document).PerTurn().Within(_ => restage)
               from settled in Scopes.Released(Scopes.Clear(_motion))
               from projected in HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler, handler => canvas.ProjectionChanged -= handler)
                   .Within(_ => moved)
               from resized in when(OperatingSystem.IsWindows(), Resized).As()
               select unit).Scoped(Some(_scope))
           from measured in restage
           select unit;

    private IO<Unit> Answered(Stage next)
        => when(OwnsDocument && _staged.Value != Some(next),
            _staged.Exchange(_ => Some(next)).Bind(last => _answer(new HostSignal.Staged(next)).Map(unit)
                .Catch(error => _staged.Exchange(current => current == Some(next) ? last : current).Map(unit) >> IO.fail<Unit>(error)).As())).As();

    private IO<Unit> Resized
        => (HostEvent.Of<EventArgs>(handler => canvas.SizeChanged += handler, handler => canvas.SizeChanged -= handler).Signal()
            + HostEvent.Of<EventArgs>(handler => canvas.Shown += handler, handler => canvas.Shown -= handler).Signal()).PerTurn().Within(_ => Cover);

    public IO<Unit> Cover
        => IO.lift(() => OperatingSystem.IsWindows()
            ? Conversions.Required(canvas.ParentWindow, subject: nameof(canvas.ParentWindow)).Map(editor => new CoveredView(s_region, editor.NativeHandle) {
                Part = Placed(editor.RectangleFromScreen(canvas.RectangleToScreen(new RectangleF(canvas.Size)))),
            })
            : Fin.Succ(new CoveredView(s_region, canvas.NativeHandle))).Bind(covered => docked.Cover([covered]));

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

    public void Dispose() => _scope.Dispose();
}
