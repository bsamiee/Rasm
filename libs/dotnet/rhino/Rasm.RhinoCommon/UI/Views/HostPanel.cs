using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanelClose {
    public static readonly PanelClose Document = new();
    public static readonly PanelClose Panel = new();
}

public closed record DockPlacement {
    public sealed record Last : DockPlacement;

    public sealed record Beside(Guid Panel) : DockPlacement;

    public sealed record Into(Guid DockBar) : DockPlacement;

    public sealed record Floating : DockPlacement;
}

public sealed record HostPanel(Guid Id) {

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict()).OnMainThread;

    public static IO<Seq<T>> Live<T>(RhinoDoc doc) where T : class => IO.lift(() => Conversions.Rows(Panels.GetPanels<T>(doc))).OnMainThread;

    public IO<bool> Visible(bool isSelectedTab) => IO.lift(() => Panels.IsPanelVisible(Id, isSelectedTab)).OnMainThread;

    public IO<bool> Visible(RhinoDoc doc, bool isSelectedTab) => IO.lift(() => Visibility(doc, isSelectedTab)).OnMainThread;

    private unsafe Fin<bool> Visibility(RhinoDoc doc, bool isSelectedTab)
        => Native.Available && !doc.IsHeadless
            ? Native.Value<bool>(Id, visible => HostNative.rhino_panel_visible(doc.RuntimeSerialNumber, Id, isSelectedTab, visible))
            : RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && Panels.IsPanelVisible(Id, isSelectedTab);

    public IO<Option<UnitPoint>> Side(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(Panels.GetPanels(Id, doc))
                .Choose(static panel => panel is Eto.Forms.Control { Loaded: true, Visible: true } control ? Some(control) : None).Head)
            .Bind(found => found.Match(
                Some: control => control switch {
                    Eto.Forms.Container container when container.FindChild<InterfaceControl>() is { Loaded: true } child =>
                        child.Host.Hosted.Stage.Map(static stage => stage.Panel.Map(static panel => panel.Edge)),
                    _ => IO.lift(() => Edge(doc, control)),
                },
                None: static () => IO.pure(Option<UnitPoint>.None))).OnMainThread;

    private static Option<UnitPoint> Edge(RhinoDoc doc, Eto.Forms.Control control) {
        Eto.Drawing.PointF origin = control.PointToScreen(Eto.Drawing.PointF.Empty);
        Seq<Eto.Drawing.RectangleF> views = toSeq(doc.Views.GetViewList(ViewTypeFilter.All))
            .Filter(static view => !view.Floating).Map(static view => ViewportArea.Logical(view.ScreenRectangle)).Strict();
        return views.Head.Map(first => views.Tail.Fold(first, Eto.Drawing.RectangleF.Union)).Bind(bounds =>
            origin.Y >= bounds.Bottom ? Some(UnitPoint.Bottom)
                : origin.Y + control.Height <= bounds.Top ? Some(UnitPoint.Top)
                : origin.X >= bounds.Right ? Some(UnitPoint.Trailing)
                : origin.X + control.Width <= bounds.Left ? Some(UnitPoint.Leading)
                : None);
    }

    public DocumentEvent<PanelEventArgs> Changed
        => (HostEvent.Of<ShowPanelEventArgs>(static h => Panels.Show += h, static h => Panels.Show -= h).Choose(static args => Some<PanelEventArgs>(args))
                + HostEvent.Of<PanelEventArgs>(static h => Panels.Closed += h, static h => Panels.Closed -= h))
            .Choose(args => Conversions.Present(args.PanelId == Id, args))
            .Documented(static args => Some(args.DocumentSerialNumber));

    public HostEvent<bool> Shown(RhinoDoc doc)
        => (Changed.In(doc).Signal() + DocumentEvents.Activated.In(doc).Signal())
            .PerTurn().Choose(_ => Visibility(doc, isSelectedTab: true).ToOption());

    // --- [CHANGES]

    public IO<Unit> Show(RhinoDoc doc, bool makeSelectedPanel = true)
        => IO.lift(() => !doc.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
            .Bind(active => Native.Available && !doc.IsHeadless
                ? IO.lift(() => HostNative.rhino_panel_open(doc.RuntimeSerialNumber, Id, makeSelectedPanel).ToFin(Id, unit))
                : active
                    ? IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel))
                    : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, (Id, doc.RuntimeSerialNumber)))).OnMainThread;

    public IO<Unit> Place(DockPlacement at)
        => (at switch {
            DockPlacement.Last => IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel: true)),
            DockPlacement.Beside { Panel: var sibling } => Calls.Accepted(() => Panels.OpenPanelAsSibling(Id, sibling, makeSelectedPanel: true)),
            DockPlacement.Into { DockBar: var bar } => IO.lift(() =>
                from known in Fault.Unless(Panels.DockBarIdInUse(bar), RhinoReason.Missing, bar)
                let placed = Panels.OpenPanel(bar, Id, makeSelectedPanel: true)
                from accepted in Fault.Unless(placed == bar, RhinoReason.Declined, (Id, Requested: bar, Placed: placed))
                select unit),
            DockPlacement.Floating => Float(Panels.FloatPanelMode.Show),
        }).OnMainThread;

    public IO<Unit> Place(RhinoDoc doc, DockPlacement at)
        => at is DockPlacement.Last ? Show(doc) : WhileActive(doc, Place(at));

    public IO<Unit> Float(Panels.FloatPanelMode mode) => Calls.Accepted(() => Panels.FloatPanel(Id, mode)).OnMainThread;

    public IO<Unit> Float(RhinoDoc doc, Panels.FloatPanelMode mode) => WhileActive(doc, Float(mode));

    private IO<Unit> WhileActive(RhinoDoc doc, IO<Unit> change)
        => (IO.lift(() => Fault.Unless(!doc.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
            RhinoReason.Unavailable, (Id, doc.RuntimeSerialNumber))) >> change).OnMainThread;

    public IO<Unit> Mark(RhinoDoc doc, IconResource icon)
        => (from panel in Calls.Of(() => Panels.GetPanel(Id, doc))
            from drawn in Icons.DrawingIcon(icon, IconSlot.PanelTab)
            from marked in IO.lift(() => Panels.ChangePanelIcon(panel.GetType(), drawn))
            select unit).OnMainThread;

    public IO<Unit> Close(RhinoDoc doc) => IO.lift(() => Panels.ClosePanel(Id, doc)).OnMainThread;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedPanel<TSelf> : HostedPanel<TSelf, HostView.Panel>, IPanel where TSelf : DefinedPanel<TSelf>, IDefined<HostView.Panel> {
    protected DefinedPanel(RhinoDoc document) : base(document, static mounted => mounted) => TSelf.Definition.MinimumSize.Iter(size => MinimumSize = size);

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => ignore(Session.Run(Hosted.Showing(visible: true)));

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => ignore(Session.Run(Hosted.Showing(visible: false)));

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument)
        => ignore(Session.Run(
            from hidden in Hosted.Showing(visible: false)
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerialNumber)))
            from closed in TSelf.Definition.Closing(doc, onCloseDocument ? PanelClose.Document : PanelClose.Panel)
            select unit));
}
