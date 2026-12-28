using System.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents.Views;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct ViewportIdentity(uint Document, uint View, Guid Id) {
    internal static Option<ViewportIdentity> Of(RhinoView? view, Guid id)
        => view is { Document: { IsClosing: false } owner } && id != Guid.Empty
            ? Some(new ViewportIdentity(owner.RuntimeSerialNumber, view.RuntimeSerialNumber, id)) : None;
}

internal abstract class ViewControl<T>()
    : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Screen.DisplayBounds.Width, (int)Screen.DisplayBounds.Height)) {
    private readonly Ref<Option<T>> _submitted = Ref(Option<T>.None);

    protected Option<T> Take(Func<T, bool> matches)
        => atomic(() => {
            Option<T> submitted = _submitted.Value.Filter(matches);
            _ = submitted.Iter(_ => ignore(_submitted.Swap(static _ => None)));
            return submitted;
        });

    protected Unit Submit(MouseState mouse, T work) {
        _ = atomic(() => _submitted.Swap(_ => Some(work)));
        RunCommand(mouse);
        return unit;
    }

    protected abstract IO<Unit> Ran(RhinoDoc doc, T work);

    protected sealed override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
        => Take(static _ => true).Match(
            Some: work => Session.Run(Ran(doc, work)).Match(Succ: static _ => Result.Success,
                Fail: static error => error.IsCancellation || error.Only(RhinoReason.Declined) ? Result.Cancel : Result.Failure),
            None: static () => Result.Nothing);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MouseSites {
    extension(MouseState mouse) {
        internal Option<T> At<T>(Func<ViewportIdentity, RhinoViewport, Point2d, Option<T>> run)
            => Optional(mouse.View).Bind(view => {
                PointF device = mouse.DeviceLocation;
                Point2d at = new(device.X, device.Y);
                return view is RhinoPageView page ? InPage(page, mouse.FrustumLine, at, run)
                    : ViewportIdentity.Of(view, view.MainViewport.Id).Bind(site => run(site, view.MainViewport, at));
            });
    }

    private static Option<T> InPage<T>(RhinoPageView layout, Line ray, Point2d at, Func<ViewportIdentity, RhinoViewport, Point2d, Option<T>> run) {
        Seq<ViewportRef> rows = Viewports.Members(Seq(layout), details: true);
        try {
            return rows.Bind(Matching).Take(2).Strict() is [var match]
                ? ViewportIdentity.Of(match.Row.View, match.Row.Id).Bind(site => run(site, match.Row.Viewport, match.Client)) : None;
        } finally {
            _ = rows.Iter(static row => row.Dispose());
        }

        Seq<(ViewportRef Row, Point2d Client)> Matching(ViewportRef row)
            => (from screen in Viewports.Screen(row.Viewport)
                from reported in Viewports.Sight(ray, row.Viewport.CameraZ)
                select Seq(at, Viewports.ToLocal(screen.Port, at)).Distinct()
                    .Filter(client => Viewports.Sight(row.Viewport, Viewports.ToParent(screen.Port, client))
                        .Exists(candidate => candidate.EpsilonEquals(reported, double.Max(1d, candidate.Length) * RhinoMath.SqrtEpsilon))
                        && ViewportFrame.Contains(row.Viewport, screen, client))
                    .Map(client => (row, client)).Strict()).IfNone([]);
    }
}
