using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ViewportFocus {
    public sealed record Model(Guid View) : ViewportFocus;

    public sealed record Sheet(Guid View) : ViewportFocus;

    public sealed record Detail(Guid View, Guid Object) : ViewportFocus;

    public abstract Guid View { get; init; }

    internal static ViewportFocus Of(RhinoView view, Option<Guid> detail)
        => view is RhinoPageView page
            ? detail.Match<ViewportFocus>(Some: id => new Detail(page.MainViewport.Id, id), None: () => new Sheet(page.MainViewport.Id))
            : new Model(view.MainViewport.Id);

    public ViewportTarget Target
        => this switch {
            Detail { Object: var detail } => new ViewportTarget.Detail(detail, View),
            Model or Sheet => new ViewportTarget.Id(View),
        };
}
