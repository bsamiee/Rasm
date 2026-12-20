using Eto.Drawing;
using Eto.Forms;
using Rasm.Eto;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Editing.Values;
using Rasm.Traversals;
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

public sealed record PanelIdentity(Guid DefinitionId, PanelScope Scope, Option<Guid> DockBar, Option<Window> Window);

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
    public DockPlacement Placement { get; init; } = new DockPlacement.Last();

    internal bool IsApplication => Kind is PanelType.System && !HostUtils.RunningOnOSX;

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict()).OnMainThread;

    public static IO<Seq<T>> Live<T>(uint documentSerialNumber) where T : class => IO.lift(() => Conversions.Rows(Panels.GetPanels<T>(documentSerialNumber))).OnMainThread;

    public static IO<Option<T>> Single<T>(uint documentSerialNumber) where T : class => IO.lift(() => Optional(Panels.GetPanel<T>(documentSerialNumber))).OnMainThread;

    public IO<Option<T>> Instance<T>(Option<uint> serial = default) where T : class
        => IO.lift(() => Panels.GetPanel(Id, IsApplication ? 0u : serial.IfNone(static () => RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u)) is T panel
            ? Some(panel) : None).OnMainThread;

    public IO<Seq<T>> Instances<T>(uint serial) where T : class => IO.lift(() => toSeq(Panels.GetPanels(Id, serial).OfType<T>()).Strict()).OnMainThread;

    private Seq<Guid> Bars() => Conversions.Rows(Panels.PanelDockBars(Id)).Filter(Available).Distinct().Strict();

    private static bool Available(Guid bar) => bar != Guid.Empty && (HostUtils.RunningOnOSX || Panels.DockBarIdInUse(bar));

    public IO<Seq<Guid>> DockBars => IO.lift(Bars).OnMainThread;

    internal PanelIdentity Identity(uint serial, Option<Window> window)
        => new(Id, IsApplication ? new PanelScope.Application() : new PanelScope.Document(serial),
            IsApplication || RhinoDoc.ActiveDoc?.RuntimeSerialNumber == serial ? Bars().Head : None, window);

    public IO<PanelIdentity> Identity(Option<RhinoDoc> doc = default)
        => (from open in IO.lift(() => doc || Optional(RhinoDoc.ActiveDoc))
            let serial = open.Map(static held => held.RuntimeSerialNumber).IfNone(0u)
            from live in Instance<Control>(Some(serial))
            let window = live.Bind(static panel => Optional(panel.ParentWindow))
                || open.Bind(static held => Optional(RhinoEtoApp.MainWindowForDocument(held)))
            select Identity(serial, window)).OnMainThread;

    public IO<bool> Visible(bool isSelectedTab) => IO.lift(() => Panels.IsPanelVisible(Id, isSelectedTab)).OnMainThread;

    public IO<bool> Visible(RhinoDoc doc, bool isSelectedTab) => IO.lift(() => Visibility(doc, isSelectedTab)).OnMainThread;

    private unsafe Fin<bool> Visibility(RhinoDoc doc, bool isSelectedTab)
        => IsApplication
            ? Panels.IsPanelVisible(Id, isSelectedTab)
            : Native.Available && !doc.IsHeadless
                ? Native.Value<bool>(Id, visible => HostNative.rhino_panel_visible(doc.RuntimeSerialNumber, Id, isSelectedTab, visible))
                : RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && Panels.IsPanelVisible(Id, isSelectedTab);

    public IO<Option<UnitPoint>> Side(RhinoDoc doc)
        => Instances<Control>(doc.RuntimeSerialNumber).Bind(controls => controls.Find(static control => control is { Loaded: true, Visible: true }).Match(
                Some: control => control switch {
                    Container container when container.FindChild<InterfaceControl>() is { Loaded: true } child =>
                        child.Host.Hosted.Stage.Map(static stage => stage.Panel.Map(static panel => panel.Edge)),
                    _ => IO.lift(() => Edge(doc, control)),
                },
                None: static () => IO.pure(Option<UnitPoint>.None))).OnMainThread;

    private static Option<UnitPoint> Edge(RhinoDoc doc, Control control) {
        PointF origin = control.PointToScreen(PointF.Empty);
        Seq<RectangleF> views = toSeq(doc.Views.GetViewList(ViewTypeFilter.All))
            .Filter(static view => !view.Floating).Map(static view => ViewportArea.Logical(view.ScreenRectangle)).Strict();
        return views.Head.Map(first => views.Tail.Fold(first, RectangleF.Union)).Bind(bounds =>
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
        => doc.Match(Some: Changed.In, None: () => Changed).Choose(static args => Some<PanelTransition>(args switch {
            ShowPanelEventArgs { Show: true } => new PanelTransition.Shown(args.DocumentSerialNumber, ShowPanelReason.Show),
            ShowPanelEventArgs => new PanelTransition.Hidden(args.DocumentSerialNumber, ShowPanelReason.Hide),
            _ => new PanelTransition.Closed(args.DocumentSerialNumber, args.Document is { IsClosing: true } ? PanelClose.Document : PanelClose.Panel),
        }));

    public HostEvent<bool> Shown(RhinoDoc doc)
        => (Changed.In(doc).Signal() + DocumentEvents.Activated.In(doc).Signal())
            .PerTurn().Choose(_ => Visibility(doc, isSelectedTab: true).ToOption());

    // --- [CHANGES]

    internal IO<Unit> Present(Panels.FloatPanelMode mode, Option<RhinoDoc> document = default)
        => (from owner in IO.lift(() => IsApplication ? Option<RhinoDoc>.None : Conversions.Required(document || Optional(RhinoDoc.ActiveDoc)).Map(static doc => Some(doc)))
            from changed in (Placement, mode) switch {
                (DockPlacement.Floating, _) => Float(mode, owner),
                (_, Panels.FloatPanelMode.Show) => Restore(owner),
                (_, Panels.FloatPanelMode.Hide) => Close(owner),
                (_, Panels.FloatPanelMode.Toggle) => owner.Match(
                    Some: doc => Visible(doc, isSelectedTab: true), None: () => Visible(isSelectedTab: true)).Bind(shown => shown ? Close(owner) : Restore(owner)),
            }
            select unit).OnMainThread;

    public IO<Unit> Show(Option<RhinoDoc> doc = default, bool makeSelectedPanel = true)
        => (from target in IO.lift(() => doc.Filter(open => !IsApplication && !open.IsHeadless && Native.Available))
            from shown in target.Match(
                Some: open => IO.lift(() => HostNative.rhino_panel_open(open.RuntimeSerialNumber, Id, makeSelectedPanel).ToFin(Id, unit)),
                None: () => WhileActive(doc, IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel))))
            select unit).OnMainThread;

    internal IO<Unit> Restore(Option<RhinoDoc> doc)
        => IO.lift(() => Placement switch {
            DockPlacement.Beside when doc.Exists(static open => RhinoDoc.ActiveDoc?.RuntimeSerialNumber != open.RuntimeSerialNumber) || !Bars().IsEmpty => new DockPlacement.Last(),
            DockPlacement.Beside { Panel: var sibling } when HostUtils.RunningOnOSX => new HostPanel(sibling).Bars() switch {
                [var bar] => new DockPlacement.Into(bar),
                _ => new DockPlacement.Last(),
            },
            _ => Placement,
        }).Bind(at => Place(at, doc)).OnMainThread;

    public IO<Unit> Place(DockPlacement at, Option<RhinoDoc> doc = default)
        => at switch {
            DockPlacement.Last => Show(doc),
            DockPlacement.Beside { Panel: var sibling } when HostUtils.RunningOnOSX => WhileActive(doc, IO.lift(() => new HostPanel(sibling).Bars() switch {
                [var bar] => Into(bar),
                [] => Fault.Of(RhinoReason.Missing, sibling),
                _ => Fault.Of(RhinoReason.Unqualified, sibling),
            })),
            DockPlacement.Beside { Panel: var sibling } => WhileActive(doc, Calls.Accepted(() => Panels.OpenPanelAsSibling(Id, sibling, makeSelectedPanel: true))),
            DockPlacement.Into { DockBar: var bar } => WhileActive(doc, IO.lift(() => Into(bar))),
            DockPlacement.Floating => Float(Panels.FloatPanelMode.Show, doc),
        };

    private Fin<Unit> Into(Guid bar)
        => from known in Fault.Unless(Available(bar), RhinoReason.Missing, bar)
           let placed = Panels.OpenPanel(bar, Id, makeSelectedPanel: true)
           from accepted in Fault.Unless(HostUtils.RunningOnOSX ? Bars().Exists(id => id == bar) : placed == bar, RhinoReason.Declined, (Id, Requested: bar, Placed: placed))
           select unit;

    public IO<Unit> Float(Panels.FloatPanelMode mode, Option<RhinoDoc> doc = default)
        => WhileActive(doc, Calls.Accepted(() => Panels.FloatPanel(Id, mode)));

    private IO<Unit> WhileActive(Option<RhinoDoc> doc, IO<Unit> change)
        => (IO.lift(() => Fault.Unless(IsApplication || doc.ForAll(static open => !open.IsHeadless && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == open.RuntimeSerialNumber),
            RhinoReason.Unavailable, (Id, doc))) >> change).OnMainThread;

    public IO<Unit> Mark(IconResource icon, Option<RhinoDoc> doc = default)
        => (from instance in Instance<object>(doc.Map(static open => open.RuntimeSerialNumber))
            from panel in IO.lift(instance.ToFin(Fault.Of(RhinoReason.Missing, Id)))
            from drawn in Icons.DrawingIcon(icon, IconSlot.PanelTab)
            from marked in IO.lift(() => Panels.ChangePanelIcon(panel.GetType(), drawn))
            select unit).OnMainThread;

    public IO<Unit> Close(Option<RhinoDoc> doc = default) => IO.lift(() => Panels.ClosePanel(Id, IsApplication ? null : doc.ValueUnsafe())).OnMainThread;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedPanel<TSelf> : HostedPanel<TSelf, HostView.Panel>, IPanel where TSelf : DefinedPanel<TSelf>, IDefined<HostView.Panel> {
    private readonly uint _serial;
    private readonly HostPanel _host = TSelf.Definition.Host;
    private bool _closed;

    protected DefinedPanel(RhinoDoc document) : base(document, static mounted => mounted) {
        _serial = document.RuntimeSerialNumber;
        TSelf.Definition.MinimumSize.Iter(size => MinimumSize = size);
        ignore(Session.Run(unless(_host.IsApplication, DocumentEvents.Closing.WithHeadless().In(document)
            .Within(_ => Closing(_serial, PanelClose.Document)).Scoped(Hosted.Scope)).As()));
    }

    public PanelIdentity PanelIdentity => _host.Identity(_serial, Optional(ParentWindow));

    public Option<ShowPanelReason> LastReason { get; private set; }

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => Presented(documentSerialNumber, reason);

    private void Presented(uint serial, ShowPanelReason reason)
        => ignore(Session.Run(when(Matches(serial), (
            from visible in IO.lift(() => Panels.IsShowing(reason))
            from recorded in IO.lift(() => {
                LastReason = Some(reason);
                _closed = !visible && _closed;
            })
            from shown in Hosted.Showing(visible).Ensuring(outcome => outcome.IsFail ? Hosted.Cleared : unitIO)
            select unit).OnMainThread).As()));

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument)
        => ignore(Session.Run(when(Matches(documentSerialNumber), Closing(documentSerialNumber, onCloseDocument ? PanelClose.Document : PanelClose.Panel)).As()));

    protected override void Dispose(bool disposing) {
        ignore(when(disposing && !_closed, Closing(_serial, PanelClose.Panel)).As().RunSafe().IfFail(static error => Session.Failed(error)));
        base.Dispose(disposing);
    }

    private bool Matches(uint serial) => !IsDisposed && (_host.IsApplication || serial is 0 || serial == _serial);

    private IO<Unit> Closing(uint serial, PanelClose reason)
        => IO.lift(() => _closed).Bind(closed => unless(closed,
            IO.lift(() => { _closed = true; }) >> Hosted.Cleared.Ensuring(
                IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial is 0 ? _serial : serial)))
                    .Bind(doc => doc.Traverse(open => TSelf.Definition.Closing(open, reason)).As().Map(unit)))).As()).OnMainThread;
}
