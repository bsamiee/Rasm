using Rasm.RhinoCommon.Documents.Tables;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ViewportTarget(Guid, string) {
    public static ViewportTarget Active => default;

    public static ViewportTarget Of(RhinoView view) => view.MainViewport.Id;

    public bool FollowsActive => Value is null;

    public override string ToString() => Value?.ToString() ?? nameof(Active);
}

public readonly union ViewportSet(ViewportTarget, Seq<ViewportTarget>, ViewportSet.Every) {
    public sealed record Every(ViewTypeFilter Filter, bool Details) {
        public Option<ComponentRef<PageViewGroup>> Group { get; init; }
    }

    public bool FollowsActive
        => this switch {
            ViewportTarget target => target.FollowsActive,
            Seq<ViewportTarget> or Every => false,
            null => true,
        };

    public static ViewportSet Of(Option<Seq<Guid>> viewports)
        => viewports.Match<ViewportSet>(
            Some: static ids => ids.Map<ViewportTarget>(static id => id).Strict(),
            None: static () => ViewportTarget.Active);
}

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
