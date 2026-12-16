using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasDrag(Func<PointF, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = IO.pure(unit);

    // --- [BANDS]

    public static Padding Bands(SizeF minimum, SizeF maximum)
        => new(
            minimum.Width.Equals(maximum.Width) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize,
            minimum.Height.Equals(maximum.Height) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize);

    // --- [CAPTURE]

    public static Unit Attach(Responses responder, Func<Option<Canvas>> snapping, Func<PointF, Option<CanvasDrag>> begin) {
        Ref<Option<CanvasDrag>> held = Ref(Option<CanvasDrag>.None);
        IO<Unit> clear = IO.lift(() => snapping().Iter(static canvas => (canvas.SnapXAction, canvas.SnapYAction) = (null, null)));
        Response Finish(Func<CanvasDrag, IO<Unit>> finish)
            => Session.Run(held.Exchange(static _ => None).Bind(drag => drag
                .Map(active => finish(active).Ensuring(clear).Map(Response.Release))
                .IfNone(IO.pure(Response.Ignored)))).IfFail(Response.Release);
        Response Start(PointF at)
            => begin(at).Match(
                Some: drag => ignore(atomic(() => held.Value = Some(drag))).Return(Response.Capture),
                None: static () => Response.Ignored);
        responder.MouseDownHook += args => (args.Buttons, held.Value.IsSome) switch {
            (MouseButtons.Primary, false) => Start(args.ContentLocation),
            (MouseButtons.Primary, true) => Response.Handled,
            _ => Response.Ignored,
        };
        responder.MouseDragHook += args => held.Value.Filter(_ => args.Buttons.HasFlag(MouseButtons.Primary)).Match(
            Some: drag => ignore(Session.Run(drag.Move(args.ContentLocation))).Return(Response.Handled),
            None: static () => Response.Ignored);
        responder.MouseUpHook += args => args.Buttons is MouseButtons.Primary or MouseButtons.None
            ? Finish(static drag => drag.Commit)
            : Response.Ignored;
        responder.KeyDownHook += args => (held.Value.IsSome, args.Key, args.Modifiers) switch {
            (false, _, _) => Response.Ignored,
            (true, Keys.Escape, _) => Finish(static drag => drag.Restore),
            (true, Keys.S, Keys.None) => ignore(Session.Run(IO.lift(() => {
                Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value;
                args.Handled = true;
            }) >> clear)).Return(Response.Handled),
            (true, _, _) => Response.Handled,
        };
        responder.LostFocus += (_, _) => Finish(static drag => drag.Restore);
        return unit;
    }

    // --- [FRAMES]

    public static IO<Unit> Frame(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed)
        => Scopes.Acquired(IO.lift(() => {
            ResponseHooks region = new() { RegionBoundary = bounds };
            Padding bands = Bands(minimum, maximum);
            Option<Canvas> canvas = Optional(control as Canvas);
            IO<Unit> Show(RectangleF next) => IO.lift(() => region.RegionBoundary = next).Bind(_ => placed(next)).Ensuring(IO.lift(region.OnRedrawRequired));
            Option<CanvasDrag> Begin(PointF point) {
                RectangleF start = region.RegionBoundary;
                Option<(Canvas Canvas, SnappingConstraints Constraints)> snapping = canvas.Filter(static held => held.Document is not null)
                    .Map(static held => (held, SnappingConstraints.CreateFromDocument(held.Document)));
                ResizingFrame frame = new(start, minimum, maximum,
                    snapping.Filter(static held => ReferenceEquals(held.Canvas, Editor.Instance?.Canvas)).Map(static held => held.Constraints).ValueUnsafe());
                return frame.Begin(point, bands) switch {
                    true => new CanvasDrag(location => IO.lift(() => frame.Continue(location)).Bind(_ => Show(frame.Resized)), Show(start)),
                    false when start.Contains(point) => new CanvasDrag(location => IO.lift(() => Moved(snapping, start, point.SizeTo(location))).Bind(Show), Show(start)),
                    false => None,
                };
            }

            region.MouseOverHook += args => control.Cursor = new ResizingFrame(region.RegionBoundary, minimum, maximum).CursorAt(args.ContentLocation, bands) ?? Cursors.Default;
            region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
            _ = Attach(region, () => canvas, Begin);
            control.RegisterIResponsive(region);
            return region;
        }), region => IO.lift(() => {
            control.PopFocus(region);
            control.UnregisterIResponsive(region);
            control.Cursor = Cursors.Default;
        })).Map(unit);

    private static RectangleF Moved(Option<(Canvas Canvas, SnappingConstraints Constraints)> snapping, RectangleF start, SizeF offset) {
        bool orthogonal = FlexControl.ShiftKeyDown;
        SizeF move = (orthogonal, float.Abs(offset.Width) > float.Abs(offset.Height)) switch {
            (true, true) => new SizeF(offset.Width, 0f),
            (true, false) => new SizeF(0f, offset.Height),
            (false, _) => offset,
        };
        RectangleF moved = start.Move(move.Width, move.Height);
        return snapping.Map(held => {
            RectangleF visible = held.Canvas.VisibleFrame;
            (SnappingAction? x, SnappingAction? y) = Settings.CanvasSnapToObjects.Value ? Snap() : (null, null);
            (SnappingAction? X, SnappingAction? Y) Snap() {
                held.Constraints.SnapRectangle(moved, SnappingSettings.Current, visible, out SnappingAction? horizontal, out SnappingAction? vertical);
                return (horizontal, vertical);
            }

            held.Canvas.SnapXAction = orthogonal && move.Width is 0f ? SnappingAction.VerticalOrthoAction(start.Center.Round(), visible) : x;
            held.Canvas.SnapYAction = orthogonal && move.Height is 0f ? SnappingAction.HorizontalOrthoAction(start.Center.Round(), visible) : y;
            return moved.Move(held.Canvas.SnapXAction?.ΔX ?? 0f, held.Canvas.SnapYAction?.ΔY ?? 0f);
        }).IfNone(moved);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ResponseHooks : Responses, IResponsive {
    public Responses Responder => this;
}
