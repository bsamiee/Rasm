using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Bindings;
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

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Rhino.UI.Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict()).OnMainThread;

    public IO<Option<T>> Instance<T>(Option<uint> serial = default) where T : class
        => IO.lift(() => Rhino.UI.Panels.GetPanel(Id, IsApplication ? 0u : serial.IfNone(static () => RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u)) is T panel
            ? Some(panel) : None).OnMainThread;

    public IO<Seq<T>> Instances<T>(uint serial) where T : class => IO.lift(() => toSeq(Rhino.UI.Panels.GetPanels(Id, serial).OfType<T>()).Strict()).OnMainThread;

    private Seq<Guid> Bars() => Conversions.Rows(Rhino.UI.Panels.PanelDockBars(Id)).Filter(Available).Distinct().Strict();

    private static bool Available(Guid bar) => bar != Guid.Empty && (HostUtils.RunningOnOSX || Rhino.UI.Panels.DockBarIdInUse(bar));

    public IO<Seq<Guid>> DockBars => IO.lift(Bars).OnMainThread;

    public IO<bool> Visible(Option<RhinoDoc> doc = default, bool isSelectedTab = true)
        => IO.lift(() => doc.Match(Some: open => Visibility(open, isSelectedTab), None: () => Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab))).OnMainThread;

    private unsafe Fin<bool> Visibility(RhinoDoc doc, bool isSelectedTab)
        => IsApplication
            ? Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab)
            : Native.Available && !doc.IsHeadless
                ? Native.Value<bool>(Id, visible => NativeMethods.rhino_panel_visible(doc.RuntimeSerialNumber, Id, isSelectedTab, visible))
                : RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && Rhino.UI.Panels.IsPanelVisible(Id, isSelectedTab);

    public IO<Option<UnitPoint>> Side(RhinoDoc doc)
        => Instances<Control>(doc.RuntimeSerialNumber).Bind(controls => controls.Find(static control => control is { Loaded: true, Visible: true }).Match(
                Some: control => IO.lift(() => Edge(doc, control)),
                None: static () => IO.pure(Option<UnitPoint>.None))).OnMainThread;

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
        => (Changed.In(doc).Signal() + DocumentEvents.Activated.In(doc).Signal())
            .Signal(perTurn: true).Choose(_ => Visibility(doc, isSelectedTab: true).ToOption());

    // --- [CHANGES]

    public IO<Unit> Present(Rhino.UI.Panels.FloatPanelMode mode, Option<RhinoDoc> document = default)
        => (from owner in IO.lift(() => IsApplication ? Option<RhinoDoc>.None : Conversions.Required(document || Optional(RhinoDoc.ActiveDoc)).Map(static doc => Some(doc)))
            from changed in (Placement, mode) switch {
                (DockPlacement.Floating, _) => Float(mode, owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Show) => Restore(owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Hide) => Close(owner),
                (_, Rhino.UI.Panels.FloatPanelMode.Toggle) => Visible(owner).Bind(shown => shown ? Close(owner) : Restore(owner)),
            }
            select unit).OnMainThread;

    public IO<Unit> Show(Option<RhinoDoc> doc = default, bool makeSelectedPanel = true)
        => (from target in IO.lift(() => doc.Filter(open => !IsApplication && !open.IsHeadless && Native.Available))
            from shown in target.Match(
                Some: open => IO.lift(() => NativeMethods.rhino_panel_open(open.RuntimeSerialNumber, Id, makeSelectedPanel).ToFin(Id, unit)),
                None: () => WhileActive(doc, IO.lift(() => Rhino.UI.Panels.OpenPanel(Id, makeSelectedPanel))))
            select unit).OnMainThread;

    private IO<Unit> Restore(Option<RhinoDoc> doc)
        => IO.lift(() => Placement is DockPlacement.Beside && (doc.Exists(static open => RhinoDoc.ActiveDoc?.RuntimeSerialNumber != open.RuntimeSerialNumber) || !Bars().IsEmpty))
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
        => (IO.lift(() => Fault.Unless(IsApplication || doc.ForAll(static open => !open.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == open.RuntimeSerialNumber),
            RhinoReason.Unavailable, (Id, doc))) >> change).OnMainThread;

    public IO<Unit> Mark(IconResource icon, Option<RhinoDoc> doc = default)
        => (from instance in Instance<object>(doc.Map(static open => open.RuntimeSerialNumber))
            from panel in IO.lift(instance.ToFin(Fault.Of(RhinoReason.Missing, Id)))
            from marked in Marked(panel.GetType(), icon)
            select unit).OnMainThread;

    internal static IO<Unit> Marked(Type control, IconResource icon)
        => Scopes.Replace(s_marked, control, RhinoAppearance.Applied(None, Icons.DrawingIcon(icon, IconSlot.PanelTab).Bind(drawn => IO.lift(() => {
            Rhino.UI.Panels.ChangePanelIcon(control, fullPathToResource: null);
            Rhino.UI.Panels.ChangePanelIcon(control, drawn);
        })))).Scoped();

    public IO<Unit> Close(Option<RhinoDoc> doc = default) => IO.lift(() => Rhino.UI.Panels.ClosePanel(Id, IsApplication ? null : doc.ValueUnsafe())).OnMainThread;
}

internal abstract class PanelControl : HostFrame, IPanel, IHelp {
    private readonly HostView.Panel _view;
    private readonly HostPanel _host;
    private readonly uint _serial;
    private bool _closed;

    private protected PanelControl(HostView.Panel view, RhinoDoc document)
        : base(() => view.Open(Optional(view.Host.IsApplication ? RhinoDoc.ActiveDoc : document))) {
        (_view, _host, _serial) = (view, view.Host, Optional(document).Map(static open => open.RuntimeSerialNumber).IfNone(0u));
        view.MinimumSize.Iter(size => MinimumSize = size);
        ignore(Session.Run((_host.IsApplication
            ? DocumentEvents.Activated.Signal(perTurn: true).Within(_ => when(RhinoDoc.ActiveDoc is not null, Hosted.Reopened).As())
            : DocumentEvents.Closing.In(document).Within(_ => Closing(_serial, documentClosing: true))).Scoped(Hosted.Scope)));
    }

    public string HelpUrl => _view.HelpTopic;

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);

    private void Presented(uint serial, ShowPanelReason reason)
        => ignore(Session.Run(when(Matches(serial), (
            from visible in IO.lift(() => Rhino.UI.Panels.IsShowing(reason))
            from recorded in IO.lift(() => { _closed = !visible && _closed; })
            from shown in Hosted.Showing(visible).Ensuring(outcome => outcome.IsFail ? Hosted.Cleared : unitIO)
            select unit).OnMainThread).As()));

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument)
        => ignore(Session.Run(when(Matches(documentSerialNumber), Closing(documentSerialNumber, onCloseDocument)).As()));

    private bool Matches(uint serial) => !IsDisposed && (_host.IsApplication || serial is 0 || serial == _serial);

    private IO<Unit> Closing(uint serial, bool documentClosing)
        => IO.lift(() => _closed).Bind(closed => unless(closed,
            IO.lift(() => { _closed = true; }) >> Hosted.Cleared.Ensuring(
                IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial is 0 ? _serial : serial)))
                    .Bind(doc => doc.Traverse(open => _view.Closing(open, documentClosing)).As().Map(static _ => unit)))).As()).OnMainThread;

    protected override void Dispose(bool disposing) {
        ignore(when(disposing && !_closed, Closing(_serial, documentClosing: false)).As().RunSafe().IfFail(static error => Session.Failed(error)));
        base.Dispose(disposing);
    }
}
