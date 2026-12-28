using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One view: a viewport, a layout or its detail by its id, or a view by its title. The active one where nothing is named")]
public readonly union ViewportTarget(Guid, string) {
    public static ViewportTarget Active => default;

    public static ViewportTarget Of(RhinoView view) => view.MainViewport.Id;

    [Description("Follows a person from one view to the next")]
    public bool FollowsActive => Value is null;

    public override string ToString() => Value?.ToString() ?? nameof(Active);
}

[Description("Views chosen together: one, several, or every view of a kind at the time it is asked for. The active one where nothing is named")]
public readonly union ViewportSet(ViewportTarget, Seq<ViewportTarget>, ViewportSet.Every) {
    public sealed record Every(ViewTypeFilter Filter, bool Details) {
        [Description("Layouts of this page group, in place of the views the filter lets through")]
        public Option<ComponentRef<PageViewGroup>> Group { get; init; }
    }

    [Description("Follows a person from one view to the next")]
    public bool FollowsActive
        => this switch {
            ViewportTarget target => target.FollowsActive,
            Seq<ViewportTarget> or Every => false,
            null => true,
        };

    internal static ViewportSet Of(Option<Seq<Guid>> viewports)
        => viewports.Match<ViewportSet>(
            Some: static ids => ids.Map<ViewportTarget>(static id => id).Strict(),
            None: static () => ViewportTarget.Active);
}

[Description("A view found in its document. A detail that is not active is edited on a copy of its viewport, which Commit writes back")]
public sealed class ViewportRef : IDisposable {
    public ViewportRef(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail = default, bool pending = false) {
        (View, Viewport, Detail) = (view, viewport, detail);
        Pending = detail.Filter(_ => pending);
        Id = Pending.Map(static held => held.DetailGeometry.Viewport.Id).IfNone(() => viewport.Id);
    }

    public RhinoView View { get; }

    public RhinoViewport Viewport { get; }

    public Guid Id { get; }

    public Option<DetailViewObject> Detail { get; }

    public Option<DetailViewObject> Pending { get; }

    public ViewportTarget Target => Detail.Map(static detail => detail.Id).IfNone(() => View.MainViewport.Id);

    public bool ProjectionLocked => Viewport.LockedProjection || Detail.Exists(static detail => detail.DetailGeometry is { IsProjectionLocked: true });

    public IO<Unit> Commit => Pending.Traverse(static detail => Calls.Accepted(detail.CommitViewportChanges)).As().Map(static _ => unit).OnMainThread;

    public void Dispose() => Viewport.Dispose();
}
