using System.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.Input;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceTool(Func<FaceHit, bool> Accepts, Func<FaceHit, HeldKey, IO<Unit>> Clicked) {
    public Func<Option<FaceHit>, IO<Unit>> Hovered { get; init; } = static _ => unitIO;
    public Func<FaceHit, Option<string>> Tooltip { get; init; } = static _ => None;

    public IO<Unit> Hold(RhinoDoc doc, IO<Unit> ended)
        => (from surfaces in IO.lift(() => new Surfaces(this, doc) { DisplayOrder = 0 })
            from added in Scopes.Acquired(Calls.Accepted(() => doc.ViewUserInterface.Add(surfaces)),
                _ => IO.lift(surfaces.Unregister).Ensuring(IO.lift(() => surfaces.Reported(None))).OnMainThread)
            from moved in Pointer.Events.In(doc).Within(mouse => IO.lift(() => ignore(surfaces.Yields = mouse.Kind is not MouseEventKind.Leave && mouse.Args.IsOverGumball())))
            from escaped in HeldKeys.Escaped.Within(_ => IO.lift(() => surfaces.Idle).Bind(idle => when(idle, ended).As()))
            select unit).OnMainThread;

    private sealed class Surfaces(SurfaceTool tool, RhinoDoc doc)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Screen.DisplayBounds.Width, (int)Screen.DisplayBounds.Height)) {
        private (PointF At, uint View, uint Projection) _site;
        private Option<FaceHit> _hovered;
        private Option<(FaceHit Hit, PointF At)> _armed;
        private Option<FaceHit> _submitted;

        internal bool Yields { get; set; }

        internal bool Idle => !doc.IsClosing && !doc.IsCommandRunning && !RhinoGet.InGet(doc);

        internal Unit Reported(Option<FaceHit> hit) {
            bool changed = hit != _hovered;
            _hovered = hit;
            Tooltip = Conversions.Unset(hit.Bind(tool.Tooltip));
            return changed ? ignore(Session.Run(tool.Hovered(hit))) : unit;
        }

        private Option<FaceHit> Picked(MouseState mouse)
            => mouse.At((site, viewport, client) => {
                Point2d parent = Viewports.ToParent(viewport.Bounds, client);
                return Conversions.Present(site.Document == doc.RuntimeSerialNumber, new System.Drawing.Point((int)double.Round(parent.X), (int)double.Round(parent.Y)))
                    .Bind(at => Session.Run(Picks.Face(viewport, at, tool.Accepts)).ToOption().Flatten());
            });

        protected override bool IsMouseOver(MouseState mouse) {
            (PointF At, uint View, uint Projection) site = (mouse.DeviceLocation, mouse.View?.RuntimeSerialNumber ?? 0u, mouse.View?.ActiveViewport.ChangeCounter ?? 0u);
            bool settled = site == _site;
            _site = site;
            return mouse.Button switch {
                MouseButton.None => Reported(!Idle || Yields ? None : settled ? _hovered : Picked(mouse)).Return(_hovered.IsSome),
                MouseButton.Left => _armed.IsSome || (settled && _hovered.IsSome),
                _ => false,
            };
        }

        protected override void OnMouseLeave(MouseState mouse) => ignore(Reported(None));

        protected override void OnMouseDown(MouseState mouse)
            => _armed = Conversions.Present(Idle && mouse.Button is MouseButton.Left, mouse).Bind(Picked).Map(hit => (hit, mouse.DeviceLocation));

        protected override void OnMouseUp(MouseState mouse) {
            _submitted = _armed.Filter(press => float.Hypot(mouse.DeviceLocation.X - press.At.X, mouse.DeviceLocation.Y - press.At.Y)
                <= ModelAidSettings.MousePickboxRadius * mouse.DpiScale).Map(static press => press.Hit);
            _armed = None;
            _ = _submitted.Iter(_ => RunCommand(mouse));
        }

        protected override Result OnRunCommand(RhinoDoc document, RunMode mode, MouseState mouse) {
            Option<FaceHit> submitted = _submitted;
            _submitted = None;
            return submitted.Match(
                Some: hit => Session.Run(HeldKeys.Read.Bind(keys => tool.Clicked(hit, keys))).Match(Succ: static _ => Result.Success, Fail: static error =>
                    error.IsCancellation || error.Only(RhinoReason.Declined) ? Result.Cancel : Result.Failure),
                None: static () => Result.Nothing);
        }
    }
}
