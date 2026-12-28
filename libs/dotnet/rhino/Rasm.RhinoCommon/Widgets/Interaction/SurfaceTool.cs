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

    private Option<Func<FaceHit, Option<FaceHit>, EditPhase, IO<Unit>>> Dragged { get; init; }

    [Description("Takes a drag from one accepted face, with the accepted face under the pointer where there is one. Preview comes as it moves, Commit where it is let go, Cancel on Escape or once the button came up unheard")]
    public SurfaceTool Dragging(Func<FaceHit, Option<FaceHit>, EditPhase, IO<Unit>> dragged) => this with { Dragged = Some(dragged) };

    private IO<Unit> Drag(FaceHit from, Option<FaceHit> over, EditPhase phase) => Dragged.Map(run => run(from, over, phase)).IfNone(unitIO);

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
                _ => IO.lift(surfaces.Unregister).Ensuring(IO.lift(() => (surfaces.Abandoned(), surfaces.Reported(None)))).OnMainThread)
            from moved in Pointer.Events.In(doc).Within(mouse => IO.lift(() => ignore(surfaces.Yields = mouse.Kind is not MouseEventKind.Leave && mouse.Args.IsOverGumball())))
            from escaped in HeldKeys.Escaped.Within(_ => IO.lift(() => !surfaces.Abandoned() && IsIdle(doc)).Bind(ends => when(ends, ended).As()))
            select unit).OnMainThread;

    private sealed class Surfaces(SurfaceTool tool, RhinoDoc doc)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Screen.DisplayBounds.Width, (int)Screen.DisplayBounds.Height)) {
        private (PointF At, uint View, uint Projection) _site;
        private Option<FaceHit> _hovered;
        private Option<(FaceHit Hit, PointF At, bool Dragged)> _armed;
        private Option<IO<Unit>> _submitted;

        internal bool Yields { get; set; }

        internal Unit Reported(Option<FaceHit> hit) {
            bool changed = hit != _hovered;
            _hovered = hit;
            Tooltip = Conversions.Unset(hit.Bind(tool.Tooltip));
            return changed ? ignore(Session.Run(HeldKeys.Read.Bind(keys => tool.Hovered(hit, keys)))) : unit;
        }

        internal bool Abandoned() {
            Option<FaceHit> dragged = _armed.Filter(static press => press.Dragged).Map(static press => press.Hit);
            _armed = dragged.IsSome ? None : _armed;
            _ = dragged.Iter(from => ignore(Session.Run(tool.Drag(from, None, EditPhase.Cancel))));
            return dragged.IsSome;
        }

        private static bool Apart(PointF at, MouseState mouse)
            => float.Hypot(mouse.DeviceLocation.X - at.X, mouse.DeviceLocation.Y - at.Y) > ModelAidSettings.MousePickboxRadius * mouse.DpiScale;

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
            _ = mouse.Button is MouseButton.None && !settled && Abandoned();
            return mouse.Button switch {
                MouseButton.None => Reported(!IsIdle(doc) || Yields ? None : settled ? _hovered : Under(mouse)).Return(_hovered.IsSome),
                MouseButton.Left => _armed.IsSome || (settled && _hovered.IsSome),
                _ => false,
            };
        }

        protected override void OnMouseLeave(MouseState mouse) => ignore(Reported(None));

        protected override void OnMouseDown(MouseState mouse)
            => _armed = Conversions.Present(IsIdle(doc) && mouse.Button is MouseButton.Left, mouse).Bind(Under).Map(hit => (hit, mouse.DeviceLocation, false));

        protected override void OnMouseMove(MouseState mouse)
            => _armed.Filter(press => tool.Dragged.IsSome && (press.Dragged || Apart(press.At, mouse))).Iter(press => {
                _armed = Some(press with { Dragged = true });
                _ = Session.Run(tool.Drag(press.Hit, Under(mouse), EditPhase.Preview));
            });

        protected override void OnMouseUp(MouseState mouse) {
            _submitted = _armed.Bind(press => press.Dragged
                ? Some(tool.Drag(press.Hit, Under(mouse), EditPhase.Commit).Ensuring(outcome => outcome.IsFail ? tool.Drag(press.Hit, None, EditPhase.Cancel) : unitIO))
                : Conversions.Present(!Apart(press.At, mouse), HeldKeys.Read.Bind(keys => tool.Picked(press.Hit, keys))));
            _armed = None;
            _ = _submitted.Iter(_ => RunCommand(mouse));
        }

        protected override Result OnRunCommand(RhinoDoc document, RunMode mode, MouseState mouse) {
            Option<IO<Unit>> submitted = _submitted;
            _submitted = None;
            return submitted.Match(
                Some: static work => Session.Run(work).Match(Succ: static _ => Result.Success, Fail: static error =>
                    error.IsCancellation || error.Only(RhinoReason.Declined) ? Result.Cancel : Result.Failure),
                None: static () => Result.Nothing);
        }
    }
}
