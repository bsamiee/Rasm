using System.ComponentModel;
using System.Drawing;
using Eto.Forms;
using Rasm.Editing;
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

public sealed record SurfaceTool(Func<FaceHit, bool> Accepts, Func<FaceHit, HeldKey, IO<Unit>> Picked) {
    public Func<Option<FaceHit>, HeldKey, IO<Unit>> Hovered { get; init; } = static (_, _) => unitIO;
    public Func<FaceHit, Option<string>> Tooltip { get; init; } = static _ => None;

    [Description("Follows something carried over the views, such as an item lifted from a panel. Hovered hears what lies under it, and Picked where it is let go")]
    public Func<EditPhase, IO<bool>> Carried(RhinoDoc doc) {
        Atom<(Option<FaceHit> Hit, HeldKey Keys)> hovered = Atom((Hit: Option<FaceHit>.None, Keys: HeldKey.None));
        return phase => IO.lift(() => Session.Run(
            from hit in phase != EditPhase.Cancel && IsIdle(doc) ? Under() : IO.pure(Option<FaceHit>.None)
            from keys in HeldKeys.Read
            from answered in phase == EditPhase.Commit
                ? hit.Traverse(held => Picked(held, keys)).As().Map(static _ => unit).Ensuring(Told(None, keys)) : Told(hit, keys)
            select hit.IsSome));

        IO<Option<FaceHit>> Under()
            => Pointer.Over(doc).Bind(site => site.Match(Some: found => Picks.Face(found.Row.Viewport, found.At, Accepts), None: static () => IO.pure(Option<FaceHit>.None))).Bracket();

        IO<Unit> Told(Option<FaceHit> hit, HeldKey keys)
            => IO.lift(() => hovered.Value != (hit, keys)).Bind(changed => when(changed, hovered.SwapIO(_ => (hit, keys)) >> Hovered(hit, keys)).As());
    }

    private static bool IsIdle(RhinoDoc doc) => !doc.IsClosing && !doc.IsCommandRunning && !RhinoGet.InGet(doc);

    public IO<Unit> Hold(RhinoDoc doc, IO<Unit> ended)
        => (from surfaces in IO.lift(() => new Surfaces(this, doc) { DisplayOrder = 0 })
            from added in Scopes.Acquired(Calls.Accepted(() => doc.ViewUserInterface.Add(surfaces)),
                _ => IO.lift(surfaces.Unregister).Ensuring(IO.lift(() => surfaces.Reported(None))).OnMainThread)
            from moved in Pointer.Events.In(doc).Within(mouse => IO.lift(() => ignore(surfaces.Yields = mouse.Kind is not MouseEventKind.Leave && mouse.Args.IsOverGumball())))
            from escaped in HeldKeys.Escaped.Within(_ => IO.lift(() => IsIdle(doc)).Bind(idle => when(idle, ended).As()))
            select unit).OnMainThread;

    private sealed class Surfaces(SurfaceTool tool, RhinoDoc doc)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Screen.DisplayBounds.Width, (int)Screen.DisplayBounds.Height)) {
        private (PointF At, uint View, uint Projection) _site;
        private Option<FaceHit> _hovered;
        private Option<(FaceHit Hit, PointF At)> _armed;
        private Option<FaceHit> _submitted;

        internal bool Yields { get; set; }

        internal Unit Reported(Option<FaceHit> hit) {
            bool changed = hit != _hovered;
            _hovered = hit;
            Tooltip = Conversions.Unset(hit.Bind(tool.Tooltip));
            return changed ? ignore(Session.Run(HeldKeys.Read.Bind(keys => tool.Hovered(hit, keys)))) : unit;
        }

        private Option<FaceHit> Under(MouseState mouse)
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
                MouseButton.None => Reported(!IsIdle(doc) || Yields ? None : settled ? _hovered : Under(mouse)).Return(_hovered.IsSome),
                MouseButton.Left => _armed.IsSome || (settled && _hovered.IsSome),
                _ => false,
            };
        }

        protected override void OnMouseLeave(MouseState mouse) => ignore(Reported(None));

        protected override void OnMouseDown(MouseState mouse)
            => _armed = Conversions.Present(IsIdle(doc) && mouse.Button is MouseButton.Left, mouse).Bind(Under).Map(hit => (hit, mouse.DeviceLocation));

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
                Some: hit => Session.Run(HeldKeys.Read.Bind(keys => tool.Picked(hit, keys))).Match(Succ: static _ => Result.Success, Fail: static error =>
                    error.IsCancellation || error.Only(RhinoReason.Declined) ? Result.Cancel : Result.Failure),
                None: static () => Result.Nothing);
        }
    }
}
