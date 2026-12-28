using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ViewportTarget {
    public sealed record Active : ViewportTarget;

    public sealed record Named(string Name) : ViewportTarget;

    public sealed record Id(Guid ViewportId) : ViewportTarget;

    public sealed record Detail(Guid Object, Option<Guid> Layout = default) : ViewportTarget;

    public sealed record Serial(uint ViewSerial) : ViewportTarget;
}

public readonly union ViewportSet(ViewportTarget, Seq<ViewportTarget>, ViewportSet.Every, ViewportSet.Group) {
    public sealed record Every(ViewTypeFilter Filter, bool Details);

    public sealed record Group(ComponentRef<PageViewGroup> Address, bool Details);

    public static ViewportSet Of(Option<Seq<Guid>> viewports)
        => viewports.Match<ViewportSet>(
            Some: static ids => ids.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)).Strict(),
            None: static () => new ViewportTarget.Active());
}

public readonly record struct ViewportIdentity(uint Document, uint View, Guid Id) {
    public static Option<ViewportIdentity> Of(RhinoView? view, Guid id)
        => view is { Document: { IsClosing: false } owner } && id != Guid.Empty
            ? Some(new ViewportIdentity(owner.RuntimeSerialNumber, view.RuntimeSerialNumber, id)) : None;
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

    public Option<ViewportIdentity> Identity => ViewportIdentity.Of(View, Id);

    public ViewportFocus Focus => ViewportFocus.Of(View, Detail.Map(static detail => detail.Id));

    public ViewportTarget Target => Focus.Target;

    public bool ProjectionLocked => Viewport.LockedProjection || Detail.Exists(static detail => detail.DetailGeometry is { IsProjectionLocked: true });

    internal unsafe Fin<Unit> Write(rhino_viewport_edit edit, object held)
        => Native.Value<Unit>(Target, _ => Native.Sent<rhino_viewport_edit, rhino_status>(edit,
            stated => HostNative.rhino_viewport_edit_apply((CRhinoViewport*)Interop.NativeNonConstPointer(Viewport), stated)), Viewport, held);

    public IO<Unit> Commit => Pending.Traverse(static detail => Calls.Accepted(detail.CommitViewportChanges)).As().Map(static _ => unit).OnMainThread;

    public void Dispose() => Viewport.Dispose();
}

public sealed record ViewportFocus(Guid View, Space Space, Option<Guid> Detail = default) {
    public ViewportTarget Target => Detail.Match<ViewportTarget>(Some: detail => new ViewportTarget.Detail(detail, View), None: () => new ViewportTarget.Id(View));

    internal static ViewportFocus Of(RhinoView view, Option<Guid> detail)
        => view is RhinoPageView page ? new(page.MainViewport.Id, Space.Page, detail) : new(view.MainViewport.Id, Space.Model);
}
