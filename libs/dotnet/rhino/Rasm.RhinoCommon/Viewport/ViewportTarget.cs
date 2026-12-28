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

    public static ViewportTarget Of(Option<Guid> viewport) => viewport.Map<ViewportTarget>(static id => new Id(id)).IfNone(static () => new Active());
}

public closed record ViewportSet {
    public sealed record One(ViewportTarget Target) : ViewportSet;

    public sealed record Many(Seq<ViewportTarget> Targets) : ViewportSet;

    public sealed record Every(ViewTypeFilter Filter, bool Details) : ViewportSet;

    public sealed record Group(ComponentRef<PageViewGroup> Address, bool Details) : ViewportSet;

    public static ViewportSet Of(Option<Seq<Guid>> viewports)
        => viewports.Match<ViewportSet>(
            Some: static ids => new Many(ids.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)).Strict()),
            None: static () => new One(new ViewportTarget.Active()));
}
