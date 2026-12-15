using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanelClose {
    public static readonly PanelClose Document = new(), Panel = new();
}

public closed record DockPlacement {
    public sealed record Last : DockPlacement;

    public sealed record Beside(Guid Panel) : DockPlacement;

    public sealed record Into(Guid DockBar) : DockPlacement;

    public sealed record Floating(Panels.FloatPanelMode Mode) : DockPlacement;
}

public closed record PanelChange {
    public sealed record Placed(DockPlacement At) : PanelChange;

    public sealed record Marked(IconResource Icon) : PanelChange;

    public sealed record Closed : PanelChange;
}

public sealed record HostPanel(Guid Id) {

    // --- [READS]

    public static IO<Seq<HostPanel>> Open => IO.lift(static () => toSeq(Panels.GetOpenPanelIds()).Map(static id => new HostPanel(id)).Strict());

    public static IO<Seq<T>> Live<T>(RhinoDoc doc) where T : class => IO.lift(() => Conversions.Rows(Panels.GetPanels<T>(doc)));

    public IO<bool> Visible(bool selected) => IO.lift(() => Panels.IsPanelVisible(Id, selected));

    public DocumentEvent<PanelEventArgs> Changed
        => (HostEvent.Of<ShowPanelEventArgs>(static h => Panels.Show += h, static h => Panels.Show -= h).Choose(static args => Some<PanelEventArgs>(args))
                + HostEvent.Of<PanelEventArgs>(static h => Panels.Closed += h, static h => Panels.Closed -= h))
            .Choose(args => Conversions.Present(args.PanelId == Id, args))
            .Documented(static args => Some(args.DocumentSerialNumber));

    // --- [CHANGES]

    public IO<Unit> Change(RhinoDoc doc, PanelChange change)
        => change switch {
            PanelChange.Placed { At: var at } => Placed(at),
            PanelChange.Marked { Icon: var icon } =>
                from panel in Products.Of(() => Panels.GetPanel(Id, doc))
                from drawn in Icons.DrawingIcon(icon, IconSlot.PanelTab)
                from marked in IO.lift(() => Panels.ChangePanelIcon(panel.GetType(), drawn))
                select unit,
            PanelChange.Closed => IO.lift(() => Panels.ClosePanel(Id, doc)),
        };

    public static IO<Unit> Show(HostView.Panel panel, Panels.FloatPanelMode mode)
        => (panel.Placement, mode) switch {
            (DockPlacement.Floating, _) => Products.Accepted(() => Panels.FloatPanel(panel.Identity.GUID, mode)),
            (_, Panels.FloatPanelMode.Show) => panel.Host.Placed(panel.Placement),
            (_, Panels.FloatPanelMode.Hide) => IO.lift(() => Panels.ClosePanel(panel.Identity.GUID)),
            (_, Panels.FloatPanelMode.Toggle) => panel.Host.Visible(selected: true)
                .Bind(shown => Show(panel, shown ? Panels.FloatPanelMode.Hide : Panels.FloatPanelMode.Show)),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (panel.Identity, mode))),
        };

    private IO<Unit> Placed(DockPlacement at)
        => at switch {
            DockPlacement.Last => IO.lift(() => Panels.OpenPanel(Id, makeSelectedPanel: true)),
            DockPlacement.Beside { Panel: var sibling } => Products.Accepted(() => Panels.OpenPanelAsSibling(Id, sibling, makeSelectedPanel: true)),
            DockPlacement.Into { DockBar: var bar } => IO.lift(() => Conversions.Present(Panels.OpenPanel(bar, Id, makeSelectedPanel: true)).ToFin(Fault.Of(RhinoReason.Declined, bar))).Map(static _ => unit),
            DockPlacement.Floating { Mode: var mode } => Products.Accepted(() => Panels.FloatPanel(Id, mode)),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedPanel<TSelf> : HostedPanel<TSelf, HostView.Panel>, IPanel where TSelf : DefinedPanel<TSelf>, IDefined<HostView.Panel> {
    protected DefinedPanel(RhinoDoc document) : base(document, static mounted => mounted)
        => TSelf.Definition.MinimumSize.Iter(size => MinimumSize = size);

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => ignore(Session.Run(Hosted.Showing(visible: true)));

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => ignore(Session.Run(Hosted.Showing(visible: false)));

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument)
        => ignore(Session.Run(
            from hidden in Hosted.Showing(visible: false)
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerialNumber)))
            from closed in TSelf.Definition.Closing(doc, onCloseDocument ? PanelClose.Document : PanelClose.Panel)
            select unit));
}
