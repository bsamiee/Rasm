using Rasm.RhinoCommon.Documents.Tables;
using Rhino.Display;
using Rhino.DocObjects;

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
