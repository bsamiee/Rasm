using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ViewportIdentity(uint Document, uint View, Guid Id) {
    internal static Option<ViewportIdentity> Of(RhinoView? view, Guid id)
        => view is { Document: { IsClosing: false } owner } && id != Guid.Empty
            ? Some(new ViewportIdentity(owner.RuntimeSerialNumber, view.RuntimeSerialNumber, id)) : None;
}

public sealed class ViewportRef : IDisposable {
    internal ViewportRef(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail = default, bool pending = false) {
        (View, Viewport, Detail) = (view, viewport, detail);
        Pending = detail.Filter(_ => pending);
        Id = Pending.Map(static held => held.DetailGeometry.Viewport.Id).IfNone(() => viewport.Id);
    }

    public RhinoView View { get; }

    public RhinoViewport Viewport { get; }

    public Guid Id { get; }

    public Option<DetailViewObject> Detail { get; }

    public Option<DetailViewObject> Pending { get; }

    public Option<ViewportIdentity> Identity => ViewportIdentity.Of(View, Id);

    public ViewportFocus Focus => ViewportFocus.Of(View, Detail.Map(static detail => detail.Id));

    public ViewportTarget Target => Focus.Target;

    public bool ProjectionLocked => Viewport.LockedProjection || Detail.Exists(static detail => detail.DetailGeometry is { IsProjectionLocked: true });

    public IO<Unit> Commit => Pending.Traverse(static detail => Calls.Accepted(detail.CommitViewportChanges)).As().Map(static _ => unit).OnMainThread;

    public void Dispose() => Viewport.Dispose();
}
