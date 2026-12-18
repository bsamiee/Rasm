using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanelClose {
    public static readonly PanelClose Document = new();
    public static readonly PanelClose Panel = new();
}

public closed record PanelScope {
    public sealed record Application : PanelScope;

    public sealed record Document(uint DocumentSerial) : PanelScope {
        public Option<RhinoDoc> Live => Optional(RhinoDoc.FromRuntimeSerialNumber(DocumentSerial));
    }
}

public sealed record PanelIdentity(Guid DefinitionId, PanelScope Scope, Option<Guid> DockBar, Option<Eto.Forms.Window> Window);

public closed record PanelTransition {
    public sealed record Shown(uint DocumentSerial, ShowPanelReason Reason) : PanelTransition;

    public sealed record Hidden(uint DocumentSerial, ShowPanelReason Reason) : PanelTransition;

    public sealed record Closed(uint DocumentSerial, PanelClose Reason) : PanelTransition;
}

public closed record DockPlacement {
    public sealed record Last : DockPlacement;

    public sealed record Beside(Guid Panel) : DockPlacement;

    public sealed record Into(Guid DockBar) : DockPlacement;

    public sealed record Floating : DockPlacement;
}

public sealed record HostPanel(Guid Id) {
    public PanelType Kind { get; init; } = PanelType.PerDoc;

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict()).OnMainThread;

    public static IO<Seq<T>> Live<T>(RhinoDoc doc) where T : class => IO.lift(() => Conversions.Rows(Panels.GetPanels<T>(doc))).OnMainThread;

    public static IO<Seq<T>> Live<T>(uint documentSerialNumber) where T : class => IO.lift(() => Conversions.Rows(Panels.GetPanels<T>(documentSerialNumber))).OnMainThread;

    public static IO<Option<T>> Single<T>(RhinoDoc doc) where T : class => IO.lift(() => Optional(Panels.GetPanel<T>(doc))).OnMainThread;

    public static IO<Option<T>> Single<T>(uint documentSerialNumber) where T : class => IO.lift(() => Optional(Panels.GetPanel<T>(documentSerialNumber))).OnMainThread;

    public static IO<Option<T>> Application<T>() where T : class => IO.lift(static () => Optional(Panels.GetPanel<T>(0u))).OnMainThread;

    public IO<Option<object>> Instance()
        => IO.lift(() => Optional(Panels.GetPanel(Id, Kind == PanelType.System && !HostUtils.RunningOnOSX ? 0u : RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u))).OnMainThread;

    public IO<Option<object>> Instance(RhinoDoc doc) => IO.lift(() => Optional(Panels.GetPanel(Id, doc))).OnMainThread;

    public IO<Option<object>> Instance(uint documentSerialNumber) => IO.lift(() => Optional(Panels.GetPanel(Id, documentSerialNumber))).OnMainThread;

    public IO<Seq<object>> Instances(RhinoDoc doc) => IO.lift(() => Conversions.Rows(Panels.GetPanels(Id, doc))).OnMainThread;

    public IO<Seq<object>> Instances(uint documentSerialNumber) => IO.lift(() => Conversions.Rows(Panels.GetPanels(Id, documentSerialNumber))).OnMainThread;

    public IO<Seq<Guid>> DockBars
        => IO.lift(() => Conversions.Rows(Panels.PanelDockBars(Id)).Filter(static bar => bar != Guid.Empty && Panels.DockBarIdInUse(bar)).Strict()).OnMainThread;

    public IO<PanelIdentity> Identity(Option<RhinoDoc> doc = default)
        => IO.lift(() => {
            bool isApp = Kind == PanelType.System && !HostUtils.RunningOnOSX;
            PanelScope scope = isApp
                ? new PanelScope.Application()
                : doc.Match<PanelScope>(
                    Some: static open => new PanelScope.Document(open.RuntimeSerialNumber),
                    None: static () => Optional(RhinoDoc.ActiveDoc)
                        .Match<PanelScope>(Some: static open => new PanelScope.Document(open.RuntimeSerialNumber), None: static () => new PanelScope.Application()));
            Option<Guid> dockBar = Conversions.Rows(Panels.PanelDockBars(Id)).Filter(static bar => bar != Guid.Empty && Panels.DockBarIdInUse(bar)).Head;
            Option<object> live = scope switch {
                PanelScope.Application => Optional(Panels.GetPanel(Id, 0u)),
                PanelScope.Document { DocumentSerial: var serial } => Optional(Panels.GetPanel(Id, serial)),
            };
            Option<Eto.Forms.Window> window = live.Bind(static panel => panel is Eto.Forms.Control control ? Optional(control as Eto.Forms.Window ?? control.ParentWindow) : None)
                || doc.Bind(static open => Optional(RhinoEtoApp.MainWindowForDocument(open)));
            return new PanelIdentity(Id, scope, dockBar, window);
        }).OnMainThread;

    public IO<bool> Visible(bool isSelectedTab) => IO.lift(() => Panels.IsPanelVisible(Id, isSelectedTab)).OnMainThread;

    public IO<bool> Visible(RhinoDoc doc, bool isSelectedTab) => IO.lift(() => Visibility(doc, isSelectedTab)).OnMainThread;

    private unsafe Fin<bool> Visibility(RhinoDoc doc, bool isSelectedTab)
        => Kind == PanelType.System && !HostUtils.RunningOnOSX
            ? Panels.IsPanelVisible(Id, isSelectedTab)
            : Native.Available && !doc.IsHeadless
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

    public HostEvent<PanelTransition> Transitions(Option<RhinoDoc> doc = default)
        => (HostEvent.Of<ShowPanelEventArgs>(static h => Panels.Show += h, static h => Panels.Show -= h)
                .Choose(args => Conversions.Present(args.PanelId == Id && doc.ForAll(open => args.DocumentSerialNumber == open.RuntimeSerialNumber),
                    args.Show
                        ? (PanelTransition)new PanelTransition.Shown(args.DocumentSerialNumber, ShowPanelReason.Show)
                        : new PanelTransition.Hidden(args.DocumentSerialNumber, ShowPanelReason.Hide)))
            + HostEvent.Of<PanelEventArgs>(static h => Panels.Closed += h, static h => Panels.Closed -= h)
                .Choose(args => Conversions.Present(args.PanelId == Id && doc.ForAll(open => args.DocumentSerialNumber == open.RuntimeSerialNumber),
                    (PanelTransition)new PanelTransition.Closed(args.DocumentSerialNumber, PanelClose.Panel))));

    public HostEvent<bool> Shown(RhinoDoc doc)
        => (Changed.In(doc).Signal() + DocumentEvents.Activated.In(doc).Signal())
            .PerTurn().Choose(_ => Visibility(doc, isSelectedTab: true).ToOption());

    // --- [CHANGES]

    public IO<Unit> Show(RhinoDoc doc, bool makeSelectedPanel = true)
        => (Kind == PanelType.System && !HostUtils.RunningOnOSX
            ? IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel))
            : IO.lift(() => !doc.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                .Bind(active => Native.Available && !doc.IsHeadless
                    ? IO.lift(() => HostNative.rhino_panel_open(doc.RuntimeSerialNumber, Id, makeSelectedPanel).ToFin(Id, unit))
                    : active
                        ? IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel))
                        : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, (Id, doc.RuntimeSerialNumber))))).OnMainThread;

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
        => Kind == PanelType.System && !HostUtils.RunningOnOSX
            ? Place(at)
            : at is DockPlacement.Last ? Show(doc) : WhileActive(doc, Place(at));

    public IO<Unit> Float(Panels.FloatPanelMode mode) => Calls.Accepted(() => Panels.FloatPanel(Id, mode)).OnMainThread;

    public IO<Unit> Float(RhinoDoc doc, Panels.FloatPanelMode mode)
        => Kind == PanelType.System && !HostUtils.RunningOnOSX ? Float(mode) : WhileActive(doc, Float(mode));

    private IO<Unit> WhileActive(RhinoDoc doc, IO<Unit> change)
        => (IO.lift(() => Fault.Unless(!doc.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
            RhinoReason.Unavailable, (Id, doc.RuntimeSerialNumber))) >> change).OnMainThread;

    public IO<Unit> Mark(IconResource icon)
        => (from panel in Calls.Of(() => Panels.GetPanel(Id, Kind == PanelType.System && !HostUtils.RunningOnOSX ? 0u : RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u))
            from drawn in Icons.DrawingIcon(icon, IconSlot.PanelTab)
            from marked in IO.lift(() => Panels.ChangePanelIcon(panel.GetType(), drawn))
            select unit).OnMainThread;

    public IO<Unit> Mark(RhinoDoc doc, IconResource icon)
        => (from panel in Calls.Of(() => Panels.GetPanel(Id, doc))
            from drawn in Icons.DrawingIcon(icon, IconSlot.PanelTab)
            from marked in IO.lift(() => Panels.ChangePanelIcon(panel.GetType(), drawn))
            select unit).OnMainThread;

    public IO<Unit> Close() => IO.lift(() => Panels.ClosePanel(Id)).OnMainThread;

    public IO<Unit> Close(RhinoDoc doc)
        => Kind == PanelType.System && !HostUtils.RunningOnOSX
            ? Close()
            : IO.lift(() => Panels.ClosePanel(Id, doc)).OnMainThread;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedPanel<TSelf> : HostedPanel<TSelf, HostView.Panel>, IPanel where TSelf : DefinedPanel<TSelf>, IDefined<HostView.Panel> {
    private readonly uint _documentSerial;
    private readonly PanelType _kind;
    private readonly Atom<(bool Closed, bool JustClosed)> _lifecycle = Atom((false, false));
    private readonly Atom<Option<ShowPanelReason>> _reason = Atom(Option<ShowPanelReason>.None);

    protected DefinedPanel(RhinoDoc document) : base(document, static mounted => mounted) {
        _documentSerial = document.RuntimeSerialNumber;
        _kind = TSelf.Definition.Kind.IfNone(PanelType.PerDoc);
        TSelf.Definition.MinimumSize.Iter(size => MinimumSize = size);
        if (_kind == PanelType.PerDoc || HostUtils.RunningOnOSX)
            ignore(Session.Run(DocumentEvents.Closing.WithHeadless().In(document)
                .Within(_ => TearDown(_documentSerial, PanelClose.Document))
                .Scoped(Hosted.Scope)));
    }

    public PanelIdentity PanelIdentity
        => new(
            TSelf.Definition.Identity.GUID,
            _kind == PanelType.System && !HostUtils.RunningOnOSX ? new PanelScope.Application() : new PanelScope.Document(_documentSerial),
            Conversions.Rows(Panels.PanelDockBars(TSelf.Definition.Identity.GUID)).Filter(static bar => bar != Guid.Empty && Panels.DockBarIdInUse(bar)).Head,
            Optional(ParentWindow));

    public Option<ShowPanelReason> LastReason => _reason.Value;

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) {
        if (!Matches(documentSerialNumber) || _lifecycle.Value.Closed)
            return;
        ignore(_reason.Swap(_ => Some(reason)));
        bool showing = Panels.IsShowing(reason);
        ignore(Session.Run(Hosted.Showing(showing)
            | @catch(static error => !error.Is(Errors.Cancelled), _ => Hosted.Cleared)));
    }

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) {
        if (!Matches(documentSerialNumber) || _lifecycle.Value.Closed)
            return;
        ignore(_reason.Swap(_ => Some(reason)));
        if (Panels.IsHiding(reason))
            ignore(Session.Run(Hosted.Showing(visible: false)));
    }

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument) {
        if (!Matches(documentSerialNumber))
            return;
        ignore(Session.Run(TearDown(documentSerialNumber, onCloseDocument ? PanelClose.Document : PanelClose.Panel)));
    }

    protected override void Dispose(bool disposing) {
        if (disposing)
            ignore(ClaimClose());
        base.Dispose(disposing);
    }

    private bool Matches(uint documentSerialNumber)
        => (_kind == PanelType.System && !HostUtils.RunningOnOSX) || documentSerialNumber == 0 || documentSerialNumber == _documentSerial;

    private bool ClaimClose() => _lifecycle.Swap(static state => state.Closed ? (true, false) : (true, true)).JustClosed;

    private IO<Unit> TearDown(uint documentSerialNumber, PanelClose reason)
        => IO.lift(ClaimClose).Bind(claimed => when(claimed,
            Hosted.Cleared.Ensuring(
                IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(documentSerialNumber == 0 ? _documentSerial : documentSerialNumber)))
                    .Bind(doc => doc.Traverse(open => TSelf.Definition.Closing(open, reason)).As().Map(unit)))).As()).OnMainThread;
}
