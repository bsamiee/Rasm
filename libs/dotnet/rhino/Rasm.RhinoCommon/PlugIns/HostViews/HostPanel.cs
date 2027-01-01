using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DockPlacement {
    public sealed record Last : DockPlacement;
    public sealed record Beside(Guid Panel) : DockPlacement;
    public sealed record Into(Guid DockBar) : DockPlacement;
    public sealed record Floating : DockPlacement;
}

public sealed record HostPanel(Guid Id) {
    private static readonly Ref<HashMap<Type, Owned<Unit>>> s_marked = Ref(HashMap<Type, Owned<Unit>>());

    public PanelType Kind { get; init; } = PanelType.PerDoc;
    public DockPlacement Placement { get; init; } = new DockPlacement.Last();

    internal bool IsApplication => Kind is PanelType.System && !HostUtils.RunningOnOSX;

    private static uint ActiveSerial => DocumentSource.Active.Open.Map(static current => current.RuntimeSerialNumber).IfNone(0u);

    private Seq<Guid> Bars() => Conversions.Rows(Rhino.UI.Panels.PanelDockBars(Id)).Filter(Available).Distinct().Strict();

    private static bool Available(Guid bar) => bar != Guid.Empty && (HostUtils.RunningOnOSX || Rhino.UI.Panels.DockBarIdInUse(bar));

    private unsafe Fin<bool> Visibility(RhinoDoc doc, bool isSelectedTab)
        => IsApplication
            ? Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab)
            : Native.Available && !doc.IsHeadless
                ? Native.Value<bool>(Id, visible => NativeMethods.rhino_panel_visible(doc.RuntimeSerialNumber, Id, isSelectedTab, visible))
                : ActiveSerial == doc.RuntimeSerialNumber && Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab);

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Rhino.UI.Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict()).OnMainThread;
    public IO<Seq<Guid>> DockBars => IO.lift(Bars).OnMainThread;

    public IO<Option<T>> Instance<T>(Option<uint> serial = default) where T : class
        => IO.lift(() => Rhino.UI.Panels.GetPanel(Id, IsApplication ? 0u : serial.IfNone(static () => ActiveSerial)) is T panel
            ? Some(panel) : None).OnMainThread;

    public IO<Seq<T>> Instances<T>(uint serial) where T : class => IO.lift(() => toSeq(Rhino.UI.Panels.GetPanels(Id, IsApplication ? 0u : serial).OfType<T>()).Strict()).OnMainThread;

    public IO<bool> Visible(Option<RhinoDoc> doc = default, bool isSelectedTab = true)
        => IO.lift(() => doc.Match(Some: open => Visibility(open, isSelectedTab), None: () => Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab))).OnMainThread;

    public IO<Option<UnitPoint>> Side(RhinoDoc doc)
        => Instances<Control>(doc.RuntimeSerialNumber).Map(controls => controls.Find(static control => control is { Loaded: true, Visible: true })
            .Bind(control => Edge(doc, control))).OnMainThread;

    private static Option<UnitPoint> Edge(RhinoDoc doc, Control control) {
        PointF origin = control.PointToScreen(PointF.Empty);
        Seq<RectangleF> views = toSeq(doc.Views.GetViewList(ViewTypeFilter.All))
            .Filter(static view => !view.Floating).Map(static view => RhinoAppearance.Logical(view.ScreenRectangle)).Strict();
        return views.Head.Map(first => views.Tail.Fold(first, RectangleF.Union)).Bind(bounds =>
            origin.Y >= bounds.Bottom ? Some(UnitPoint.Bottom)
                : origin.Y + control.Height <= bounds.Top ? Some(UnitPoint.Top)
                : origin.X >= bounds.Right ? Some(UnitPoint.Trailing)
                : origin.X + control.Width <= bounds.Left ? Some(UnitPoint.Leading)
                : None);
    }

    // --- [SIGNALS]

    public DocumentEvent<PanelEventArgs> Changed
        => (HostEvent.Of<ShowPanelEventArgs>(static h => Rhino.UI.Panels.Show += h, static h => Rhino.UI.Panels.Show -= h).Choose(static args => Some<PanelEventArgs>(args))
                + HostEvent.Of<PanelEventArgs>(static h => Rhino.UI.Panels.Closed += h, static h => Rhino.UI.Panels.Closed -= h))
            .Choose(args => Conversions.Present(args.PanelId == Id, args))
            .Documented(static args => Some(args.DocumentSerialNumber));

    public HostEvent<bool> Shown(RhinoDoc doc)
        => ((IsApplication ? Changed : Changed.In(doc)).Signal() + DocumentEvents.Activated.In(doc).Signal())
            .Signal(perTurn: true).Choose(_ => Visibility(doc, isSelectedTab: true).ToOption());

    // --- [CHANGES]

    public IO<Unit> Present(Rhino.UI.Panels.FloatPanelMode mode, Option<RhinoDoc> document = default)
        => (from owner in IO.lift(() => IsApplication ? Option<RhinoDoc>.None : Conversions.Required(document || DocumentSource.Active.Open).Map(static doc => Some(doc)))
            from changed in (Placement, mode) switch {
                (DockPlacement.Floating, _) => Float(mode, owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Show) => Restore(owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Hide) => Close(owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Toggle) => Visible(owner).Bind(shown => shown ? Close(owner) : Restore(owner)),
            }
            select unit).OnMainThread;

    public IO<Unit> Show(Option<RhinoDoc> doc = default, bool makeSelectedPanel = true)
        => IO.lift(() => doc.Filter(open => !IsApplication && !open.IsHeadless && Native.Available)).Bind(target => target.Match(
            Some: open => IO.lift(() => NativeMethods.rhino_panel_open(open.RuntimeSerialNumber, Id, makeSelectedPanel).ToFin(Id, unit)),
            None: () => WhileActive(doc, IO.lift(() => Rhino.UI.Panels.OpenPanel(Id, makeSelectedPanel))))).OnMainThread;

    private IO<Unit> Restore(Option<RhinoDoc> doc)
        => IO.lift(() => Placement is DockPlacement.Beside && (doc.Exists(static open => ActiveSerial != open.RuntimeSerialNumber) || !Bars().IsEmpty))
            .Bind(held => held ? Show(doc) : Place(Placement, doc)
                | @catch(error => Placement is DockPlacement.Beside && error.Only(RhinoReason.Missing, RhinoReason.Unqualified), _ => Show(doc))).OnMainThread;

    public IO<Unit> Place(DockPlacement at, Option<RhinoDoc> doc = default)
        => at switch {
            DockPlacement.Last => Show(doc),
            DockPlacement.Beside { Panel: var sibling } when HostUtils.RunningOnOSX => WhileActive(doc, IO.lift(() => new HostPanel(sibling).Bars() switch {
                [var bar] => Into(bar),
                [] => Fault.Of(RhinoReason.Missing, sibling),
                _ => Fault.Of(RhinoReason.Unqualified, sibling),
            })),
            DockPlacement.Beside { Panel: var sibling } => WhileActive(doc, Calls.Accepted(() => Rhino.UI.Panels.OpenPanelAsSibling(Id, sibling, makeSelectedPanel: true))),
            DockPlacement.Into { DockBar: var bar } => WhileActive(doc, IO.lift(() => Into(bar))),
            DockPlacement.Floating => Float(Rhino.UI.Panels.FloatPanelMode.Show, doc),
        };

    private Fin<Unit> Into(Guid bar)
        => from known in Fault.Unless(Available(bar), RhinoReason.Missing, bar)
           let placed = Rhino.UI.Panels.OpenPanel(bar, Id, makeSelectedPanel: true)
           from accepted in Fault.Unless(HostUtils.RunningOnOSX ? Bars().Exists(id => id == bar) : placed == bar, RhinoReason.Declined, (Id, Requested: bar, Placed: placed))
           select unit;

    private IO<Unit> Float(Rhino.UI.Panels.FloatPanelMode mode, Option<RhinoDoc> doc)
        => WhileActive(doc, Calls.Accepted(() => Rhino.UI.Panels.FloatPanel(Id, mode)));

    private IO<Unit> WhileActive(Option<RhinoDoc> doc, IO<Unit> change)
        => (IO.lift(() => Fault.Unless(IsApplication || doc.ForAll(static open => !open.IsHeadless && ActiveSerial == open.RuntimeSerialNumber),
            RhinoReason.Unavailable, (Id, doc))) >> change).OnMainThread;

    public IO<Unit> Mark(IconResource icon, Option<RhinoDoc> doc = default)
        => Instance<object>(doc.Map(static open => open.RuntimeSerialNumber))
            .Bind(instance => IO.lift(instance.ToFin(Fault.Of(RhinoReason.Missing, Id)))).Bind(panel => Marked(panel.GetType(), icon)).OnMainThread;

    internal static IO<Unit> Marked(Type control, IconResource icon)
        => Scopes.Replace(s_marked, control, RhinoAppearance.Applied(None, Icons.DrawingIcon(icon, IconSlot.PanelTab).Bind(drawn => IO.lift(() => {
            Rhino.UI.Panels.ChangePanelIcon(control, fullPathToResource: null);
            Rhino.UI.Panels.ChangePanelIcon(control, drawn);
        })))).Scoped();

    public IO<Unit> Close(Option<RhinoDoc> doc = default) => IO.lift(() => Rhino.UI.Panels.ClosePanel(Id, IsApplication ? null : doc.ValueUnsafe())).OnMainThread;
}

internal abstract class PanelControl : HostFrame, IPanel, IHelp {
    private readonly HostView.Panel _view;
    private readonly uint _serial;
    private Option<bool> _visible = Some(value: false);

    private protected PanelControl(Guid id, RhinoDoc document) : this(ViewCatalog.Panel(id), document) { }
    private protected PanelControl(HostView.Panel view, RhinoDoc document) : this((Session.Current.ToOption(), view), document) { }

    private PanelControl((Option<HostSession> Owner, HostView.Panel View) panel, RhinoDoc document)
        : base(() => panel.View.Open(panel.View.Host.IsApplication ? DocumentSource.Active.Open : Optional(document)), panel.Owner) {
        _view = panel.View;
        _serial = _view.Host.IsApplication ? 0u : document.RuntimeSerialNumber;
        _view.MinimumSize.Iter(size => MinimumSize = size);
        ignore(Session.Run((_serial is 0
            ? DocumentEvents.Activated.Signal(perTurn: true).Within(_ => Hosted.Cleared >> Displayed)
            : DocumentEvents.Closing.In(document).Within(_ => Closing(_serial, documentClosing: true))).Scoped(Hosted.Scope), owner: Hosted.Owner));
    }

    public string HelpUrl => Conversions.Unset(Session.Run(IO.lift(() => _view.HelpTopic), owner: Hosted.Owner).ToOption());

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);
    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);

    private IO<Unit> Displayed
        => IO.lift(() => _visible.IfNone(noneValue: false) && (_serial != 0 || DocumentSource.Active.Open.IsSome)).Bind(Hosted.Showing)
            .Ensuring(outcome => outcome.IsFail ? Hosted.Cleared : unitIO);

    private void Presented(uint serial, ShowPanelReason reason)
        => ignore(Session.Run(IO.lift(() => Rhino.UI.Panels.IsShowing(reason)).Bind(shown => when(Matches(serial) && (_visible.IsSome || shown),
            IO.lift(() => { _visible = Some(shown); }) >> Displayed).As()).OnMainThread, owner: Hosted.Owner));

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument)
        => ignore(Session.Run(when(Matches(documentSerialNumber), Closing(documentSerialNumber, onCloseDocument)).As(), owner: Hosted.Owner));

    private bool Matches(uint serial) => !IsDisposed && (_serial is 0 || serial is 0 || serial == _serial);

    private IO<Unit> Closing(uint serial, bool documentClosing)
        => IO.lift(() => _visible.IsSome).Bind(opened => when(opened,
            IO.lift(() => { _visible = None; }) >> Hosted.Cleared.Ensuring(
                IO.lift(() => _serial is 0 && serial is 0 ? DocumentSource.Active.Open : Conversions.Document(serial is 0 ? _serial : serial))
                    .Bind(doc => doc.Traverse(open => _view.Closing(open, documentClosing)).As().Map(unit)))).As()).OnMainThread;

    protected override void Dispose(bool disposing) {
        ignore(Session.With(Hosted.Owner, when(disposing, Closing(_serial, documentClosing: false)).As()).RunSafe().IfFail(static error => Session.Failed(error)));
        base.Dispose(disposing);
    }
}
