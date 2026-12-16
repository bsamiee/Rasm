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

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasDrag(Func<PointF, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = IO.pure(unit);

    // --- [BANDS]

    public static Padding Bands(SizeF minimum, SizeF maximum)
        => new(
            minimum.Width.Equals(maximum.Width) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize,
            minimum.Height.Equals(maximum.Height) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize);

    // --- [PROTOCOL]

    public static Unit Attach(Responses responder, Func<Option<Canvas>> snapping, Func<PointF, Option<CanvasDrag>> begin) {
        Atom<Option<CanvasDrag>> held = Atom(Option<CanvasDrag>.None);
        IO<Unit> unsnapped = IO.lift(() => snapping().Iter(static canvas => (canvas.SnapXAction, canvas.SnapYAction) = (null, null)));
        Func<Func<CanvasDrag, IO<Unit>>, CanvasDrag, Response> ended = (finish, drag) => Ran(
            IO.lift(() => held.Swap(static _ => None)).Bind(_ => unsnapped).Bind(_ => finish(drag)),
            Response.Release);
        responder.MouseDownHook += args => args.Buttons switch {
            MouseButtons.Primary => held.Swap(_ => begin(args.ContentLocation)).Match(Some: static _ => Response.Capture, None: static () => Response.Ignored),
            _ => Response.Ignored,
        };
        responder.MouseDragHook += args => Pressed(held, args).Match(Some: drag => Ran(drag.Move(args.ContentLocation), Response.Handled), None: static () => Response.Ignored);
        responder.MouseUpHook += args => Pressed(held, args).Match(Some: drag => ended(static held => held.Commit, drag), None: static () => Response.Ignored);
        responder.KeyDownHook += args => held.Value.Match(
            Some: drag => (args.Key, args.Modifiers) switch {
                (Keys.Escape, _) => ended(static held => held.Restore, drag),
                (Keys.S, Keys.None) => Ran(IO.lift(() => Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value).Bind(_ => IO.lift(() => args.Handled = true)).Bind(_ => unsnapped), Response.Handled),
                _ => Response.Handled,
            },
            None: static () => Response.Ignored);
        responder.LostFocus += (_, _) => held.Value.Iter(drag => ended(static held => held.Restore, drag));
        return unit;
    }

    private static Option<CanvasDrag> Pressed(Atom<Option<CanvasDrag>> held, ResponseMouseArgs args) => held.Value.Filter(_ => args.Buttons is MouseButtons.Primary);

    private static Response Ran(IO<Unit> effect, Response response) => ignore(Session.Run(effect)).Return(response);

    // --- [FRAMES]

    public static IO<Unit> Frame(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed)
        => Products.Acquired(
                IO.lift(() => Tracked(control, bounds, minimum, maximum, placed)),
                region => IO.lift(() => control.PopFocus(region)).Bind(_ => IO.lift(() => control.UnregisterIResponsive(region))).Bind(_ => IO.lift(() => control.Cursor = Cursors.Default)).Map(static _ => unit))
            .Map(static _ => unit);

    private static ResponseHooks Tracked(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed) {
        ResponseHooks region = new() { RegionBoundary = bounds };
        Padding bands = Bands(minimum, maximum);
        Func<RectangleF, IO<Unit>> shown = next => IO.lift(() => region.RegionBoundary = next).Bind(_ => placed(next)).Bind(_ => IO.lift(region.OnRedrawRequired));
        region.MouseOverHook += args => control.Cursor = Optional(new ResizingFrame(region.RegionBoundary, minimum, maximum).CursorAt(args.ContentLocation, bands)).IfNone(Cursors.Default);
        region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
        control.RegisterIResponsive(region);
        return Attach(region, () => Optional(control as Canvas), point => Began(control, region.RegionBoundary, point, bands, minimum, maximum, shown)).Return(region);
    }

    private static Option<CanvasDrag> Began(FlexControl control, RectangleF start, PointF point, Padding bands, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> shown) {
        Option<(Canvas Canvas, SnappingConstraints Constraints)> snapping = Optional(control as Canvas)
            .Filter(static canvas => canvas.Document is not null)
            .Map(static canvas => (canvas, SnappingConstraints.CreateFromDocument(canvas.Document)));
        ResizingFrame frame = new(
            start, minimum, maximum,
            snapping.Filter(static held => ReferenceEquals(held.Canvas, Editor.Instance?.Canvas)).Map(static held => held.Constraints).ValueUnsafe(),
            SnappingSettings.Current);
        Option<Func<PointF, RectangleF>> step = frame.Begin(point, bands) switch {
            true => Some<Func<PointF, RectangleF>>(location => fun<PointF>(frame.Continue)(location).Return(frame.Resized)),
            false when start.Contains(point) => Some<Func<PointF, RectangleF>>(location => Moved(snapping, start, point.SizeTo(location), FlexControl.ShiftKeyDown)),
            false => None,
        };
        return step.Map(next => new CanvasDrag(location => shown(next(location)), shown(start)));
    }

    private static RectangleF Moved(Option<(Canvas Canvas, SnappingConstraints Constraints)> snapping, RectangleF start, SizeF offset, bool orthogonal)
        => snapping.Match(
            Some: held => {
                RectangleF visible = held.Canvas.VisibleFrame;
                (SnappingAction? x, SnappingAction? y) = Settings.CanvasSnapToObjects.Value switch {
                    true => Snapped(held.Constraints, start.Move(offset.Width, offset.Height), visible),
                    false => (null, null),
                };
                (SnappingAction? snapX, SnappingAction? snapY, SizeF move) = (orthogonal, Math.Abs(offset.Width) > Math.Abs(offset.Height)) switch {
                    (true, true) => (x, SnappingAction.HorizontalOrthoAction(start.Center.Round(), visible), new SizeF(offset.Width, 0f)),
                    (true, false) => (SnappingAction.VerticalOrthoAction(start.Center.Round(), visible), y, new SizeF(0f, offset.Height)),
                    (false, _) => (x, y, offset),
                };
                (held.Canvas.SnapXAction, held.Canvas.SnapYAction) = (snapX, snapY);
                return start.Move(move.Width + (snapX?.ΔX ?? 0f), move.Height + (snapY?.ΔY ?? 0f));
            },
            None: () => start.Move(offset.Width, offset.Height));

    private static (SnappingAction? Horizontal, SnappingAction? Vertical) Snapped(SnappingConstraints constraints, RectangleF moved, RectangleF visible) {
        constraints.SnapRectangle(moved, SnappingSettings.Current, visible, out SnappingAction? horizontal, out SnappingAction? vertical);
        return (horizontal, vertical);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ResponseHooks : Responses, IResponsive {
    public Responses Responder => this;
}
