using Rasm.RhinoCommon.Documents.Units;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportFocus(Guid View, Space Space, Option<Guid> Detail = default) {
    public ViewportTarget Target => Detail.Match<ViewportTarget>(Some: detail => new ViewportTarget.Detail(detail, View), None: () => new ViewportTarget.Id(View));

    internal static ViewportFocus Of(RhinoView view, Option<Guid> detail)
        => view is RhinoPageView page ? new(page.MainViewport.Id, Space.Page, detail) : new(view.MainViewport.Id, Space.Model);
}
