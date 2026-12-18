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

public readonly record struct CanvasPointer(PointF ContentLocation, PointF ControlLocation, Keys Modifiers, float Pressure) {
    internal static CanvasPointer From(ResponseMouseArgs args) => new(args.ContentLocation, args.ControlLocation, args.Modifiers, args.Pressure);
}

public sealed record CanvasDrag(Func<CanvasPointer, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = unitIO;

    public static Padding Bands(SizeF minimum, SizeF maximum, float zoom = 1f) {
        int edge = int.CreateSaturating(float.Ceiling(ResizableAttributes<IDocumentObject>.EdgeSize / zoom));
        return new(minimum.Width < maximum.Width ? edge : 0, minimum.Height < maximum.Height ? edge : 0);
    }

    // --- [CAPTURE]

    public static IO<Unit> Attach(FlexControl control, IResponsive target, Func<CanvasPointer, Option<CanvasDrag>> begin)
        => Scopes.Acquired(IO.lift(() => {
            (Func<Response> cancel, Action detach) = Capture(target.Responder, () => control, begin);
            Canvas? canvas = control as Canvas;
            bool register = !control.ResponsivesForwards.Contains(target);
            void Cancel() {
                if (cancel() is Response.Release) control.PopFocus(target);
            }

            void DocumentChanged(object? sender, EventArgs args) => Cancel();
            if (register) control.RegisterIResponsive(target);
            if (canvas is not null) canvas.DocumentChanged += DocumentChanged;
            control.LostFocus += DocumentChanged;
            return fun(() => {
                if (canvas is not null) canvas.DocumentChanged -= DocumentChanged;
                control.LostFocus -= DocumentChanged;
                Cancel();
                detach();
                if (register) control.UnregisterIResponsive(target);
            });
        }), static release => IO.lift(release).OnMainThread).Map(unit).OnMainThread;

    internal static (Func<Response> Cancel, Action Detach) Capture(Responses responder, Func<FlexControl?> control, Func<CanvasPointer, Option<CanvasDrag>> begin) {
        (CanvasDrag Drag, FlexControl? Host, CanvasPointer Last, bool Moved)? capture = null;
        bool snapPressed = false;
        bool releasePending = false;

        Response Finish(Func<CanvasDrag, IO<Unit>> finish) {
            if (capture is not { } active) return Response.Ignored;
            capture = null;
            snapPressed = false;
            if (active.Host is { } host) host.ProjectionChanged -= Projected;
            _ = Session.Run(IO.lift(() => finish(active.Drag)).Bind(static effect => effect).Ensuring(IO.lift(() => {
                if (active.Host is Canvas canvas) {
                    (canvas.SnapXAction, canvas.SnapYAction) = (null, null);
                    canvas.ScheduleRedraw();
                }
            })));
            return Response.Release;
        }

        Response Cancel() => Finish(static drag => drag.Restore);

        Response Abandon() {
            Response response = Cancel();
            releasePending |= response is Response.Release && responder.HasFocus;
            return response;
        }

        Response ReleasePending() {
            if (!releasePending) return Response.Ignored;
            releasePending = false;
            return Response.Release;
        }

        IO<Unit> Advance(CanvasDrag drag, CanvasPointer sample)
            => IO.lift(() => drag.Move(sample)).Bind(static effect => effect);

        Response Update(CanvasPointer sample, bool force = false, bool releasing = false) {
            if (capture is not { } active) return ReleasePending();
            bool changed = sample.ContentLocation != active.Last.ContentLocation || (!releasing && sample.Pressure != active.Last.Pressure);
            bool moved = changed || active.Moved;
            capture = (active.Drag, active.Host, sample, moved);
            if (!moved || (!force && !changed && sample.Modifiers == active.Last.Modifiers)) return Response.Handled;
            if (Session.Run(Advance(active.Drag, sample)).IsFail) return Cancel();
            (active.Host as Canvas)?.ScheduleRedraw();
            return Response.Handled;
        }

        Response Press(ResponseMouseArgs args)
            => capture is not null ? Response.Handled
                : releasePending ? ReleasePending()
                : args.Buttons != MouseButtons.Primary ? Response.Ignored
                : Session.Run(IO.lift(() => begin(CanvasPointer.From(args)))).IfFail(Option<CanvasDrag>.None).Match(drag => {
                    FlexControl? host = control();
                    capture = (drag, host, CanvasPointer.From(args), false);
                    if (host is not null) host.ProjectionChanged += Projected;
                    return Response.Capture;
                }, static () => Response.Ignored);

        Response Drag(ResponseMouseArgs args)
            => args.Buttons.HasFlag(MouseButtons.Primary) ? Update(CanvasPointer.From(args)) : Response.Ignored;

        Response Release(ResponseMouseArgs args)
            => (capture, args.Buttons) switch {
                (null, _) => ReleasePending(),
                (_, MouseButtons.Primary or MouseButtons.None) =>
                    Update(CanvasPointer.From(args), releasing: true) is Response.Release ? Response.Release
                        : Finish(drag => drag.Commit | @catch(error => drag.Restore >> IO.fail<Unit>(error))),
                _ => Response.Handled,
            };

        CanvasPointer AtCurrentProjection(CanvasPointer pointer, FlexControl? host)
            => host is null ? pointer : pointer with { ContentLocation = host.Map(pointer.ControlLocation, CoordinateSystem.Control, CoordinateSystem.Content) };

        void Projected(object? sender, ProjectionChangedEventArgs args) {
            if (capture is not { Moved: true, Host: { } host } active
                || Update(AtCurrentProjection(active.Last, host), force: true) is not Response.Release) return;
            releasePending = responder.HasFocus;
            if (host.FocusObject is { } current && ReferenceEquals(current.Responder, responder)) host.PopFocus(current);
        }

        Response Key(KeyEventArgs args, bool down) {
            if (capture is not { } active) return ReleasePending();
            if (down && args.Key == Keys.Escape) return Cancel();
            if (args.Key == Keys.S && active.Host is Canvas) {
                bool toggled = !snapPressed && down && args.Modifiers == Keys.None;
                snapPressed = down;
                if (toggled) Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value;
                return toggled ? Update(AtCurrentProjection(active.Last, active.Host), force: true) : Response.Handled;
            }

            Keys key = args.Key switch {
                Keys.LeftShift or Keys.RightShift => Keys.Shift,
                Keys.LeftControl or Keys.RightControl => Keys.Control,
                Keys.LeftAlt or Keys.RightAlt => Keys.Alt,
                Keys.LeftApplication or Keys.RightApplication => Keys.Application,
                _ => Keys.None,
            };
            return key is Keys.None || !active.Moved ? Response.Handled
                : Update(AtCurrentProjection(active.Last, active.Host) with { Modifiers = down ? args.Modifiers | key : args.Modifiers & ~key });
        }

        Response Down(KeyEventArgs args) => Key(args, down: true);
        Response Up(KeyEventArgs args) => Key(args, down: false);
        Response Text(TextInputEventArgs args) => capture is null ? ReleasePending() : Response.Handled;
        void Lost(object? sender, EventArgs args) {
            releasePending = false;
            Cancel();
        }
        responder.MouseDownHook += Press;
        responder.MouseDragHook += Drag;
        responder.MouseUpHook += Release;
        responder.KeyDownHook += Down;
        responder.KeyUpHook += Up;
        responder.TextInputHook += Text;
        responder.LostFocus += Lost;
        return (Abandon, () => {
            responder.MouseDownHook -= Press;
            responder.MouseDragHook -= Drag;
            responder.MouseUpHook -= Release;
            responder.KeyDownHook -= Down;
            responder.KeyUpHook -= Up;
            responder.TextInputHook -= Text;
            responder.LostFocus -= Lost;
        });
    }

    // --- [FRAMES]

    public static IO<Unit> Frame(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed,
        Func<RectangleF, RectangleF, IO<Unit>>? committed = null, params Guid[] excludes)
        => IO.lift(() => {
            ResponseHooks region = new() { RegionBoundary = bounds };
            Option<Canvas> canvas = Optional(control as Canvas);
            Padding Edges() => Bands(minimum, maximum, control.Projection.Zoom);
            IO<Unit> Show(RectangleF next)
                => IO.lift(() => region.RegionBoundary != next).Bind(changed => when(changed,
                    IO.lift(() => region.RegionBoundary = next).Bind(placed).Ensuring(IO.lift(region.OnRedrawRequired))).As());
            Option<CanvasDrag> Begin(CanvasPointer press) {
                RectangleF start = region.RegionBoundary;
                PointF point = press.ContentLocation;
                ResizingFrame frame = new(start, minimum, maximum);
                bool sizing = frame.Begin(point, Edges());
                Option<CanvasSnap> snapping = canvas.Bind(host => CanvasSnap.For(host, excludes));
                return Optional(sizing || start.Contains(point) ? new CanvasDrag(
                    sample => IO.lift(() => sizing ? Resized(snapping, frame, point, sample.ContentLocation, sample.Modifiers)
                        : Moved(snapping, start, point.SizeTo(sample.ContentLocation), sample.Modifiers)).Bind(Show), Show(start)) {
                    Commit = IO.lift(() => region.RegionBoundary).Bind(end => end != start && committed is { } commit ? commit(start, end) : unitIO),
                } : null);
            }

            region.MouseOverHook += args => control.Cursor = new ResizingFrame(region.RegionBoundary, minimum, maximum).CursorAt(args.ContentLocation, Edges()) ?? Cursors.Default;
            region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
            return from teardown in Scopes.Released(IO.lift(() => control.Cursor = Cursors.Default).OnMainThread)
                   from registered in Attach(control, region, Begin)
                   select unit;
        }).Bind(static attach => attach).OnMainThread;

    internal static RectangleF Resized(Option<CanvasSnap> snapping, ResizingFrame frame, PointF origin, PointF point, Keys keys) {
        frame.Continue(point);
        RectangleF bounds = frame.Resized;
        return snapping.Map(held => {
            SnappingSettings settings = SnappingSettings.Current;
            RectangleF visible = held.Canvas.VisibleFrame;
            bool enabled = Settings.CanvasSnapToObjects.Value && !keys.HasFlag(Keys.Alt);
            SnappingAction? x = enabled ? Horizontal() : null;
            SnappingAction? y = enabled ? Vertical() : null;
            SnappingAction? Horizontal() {
                SnappingRule rules = (frame.ResizeLeftEdge ? SnappingRule.AlignLeftEdges : SnappingRule.AlignRightEdges) | SnappingRule.SpaceHorizontalGaps;
                if ((!frame.ResizeLeftEdge && !frame.ResizeRightEdge) || (settings.Rules & rules) is 0)
                    return null;
                RectangleF side = frame.ResizeLeftEdge
                    ? RectangleF.FromSides(bounds.Left, bounds.Top, float.Max(bounds.Right, visible.Right), bounds.Bottom)
                    : RectangleF.FromSides(float.Min(bounds.Left, visible.Left), bounds.Top, bounds.Right, bounds.Bottom);
                held.Constraints.Value.SnapRectangle(side, AtZoom(settings, held.Canvas.Projection.Zoom, rules), visible, out SnappingAction? action, out _);
                float width = bounds.Width + (frame.ResizeLeftEdge ? -action?.ΔX ?? 0f : action?.ΔX ?? 0f);
                return width >= frame.MinimumSize.Width && width <= frame.MaximumSize.Width ? action : null;
            }

            SnappingAction? Vertical() {
                SnappingRule rules = (frame.ResizeTopEdge ? SnappingRule.AlignTopEdges : SnappingRule.AlignBottomEdges) | SnappingRule.SpaceVerticalGaps;
                if ((!frame.ResizeTopEdge && !frame.ResizeBottomEdge) || (settings.Rules & rules) is 0)
                    return null;
                RectangleF side = frame.ResizeTopEdge
                    ? RectangleF.FromSides(bounds.Left, bounds.Top, bounds.Right, float.Max(bounds.Bottom, visible.Bottom))
                    : RectangleF.FromSides(bounds.Left, float.Min(bounds.Top, visible.Top), bounds.Right, bounds.Bottom);
                held.Constraints.Value.SnapRectangle(side, AtZoom(settings, held.Canvas.Projection.Zoom, rules), visible, out _, out SnappingAction? action);
                float height = bounds.Height + (frame.ResizeTopEdge ? -action?.ΔY ?? 0f : action?.ΔY ?? 0f);
                return height >= frame.MinimumSize.Height && height <= frame.MaximumSize.Height ? action : null;
            }

            (held.Canvas.SnapXAction, held.Canvas.SnapYAction) = (x, y);
            if (x is null && y is null) return bounds;
            frame.Continue(new PointF(
                x is null ? point.X : origin.X + x.ΔX + (frame.ResizeLeftEdge ? bounds.Left - frame.Original.Left : bounds.Right - frame.Original.Right),
                y is null ? point.Y : origin.Y + y.ΔY + (frame.ResizeTopEdge ? bounds.Top - frame.Original.Top : bounds.Bottom - frame.Original.Bottom)));
            return frame.Resized;
        }).IfNone(bounds);
    }

    private static RectangleF Moved(Option<CanvasSnap> snapping, RectangleF start, SizeF offset, Keys keys) {
        bool orthogonal = keys.HasFlag(Keys.Shift);
        bool horizontal = float.Abs(offset.Width) > float.Abs(offset.Height);
        SizeF move = (orthogonal, horizontal) switch {
            (true, true) => new SizeF(offset.Width, 0f),
            (true, false) => new SizeF(0f, offset.Height),
            (false, _) => offset,
        };
        RectangleF moved = start.Move(move.Width, move.Height);
        return snapping.Map(held => {
            RectangleF visible = held.Canvas.VisibleFrame;
            (SnappingAction? x, SnappingAction? y) = Settings.CanvasSnapToObjects.Value && !keys.HasFlag(Keys.Alt) ? Snap() : (null, null);
            (SnappingAction? X, SnappingAction? Y) Snap() {
                held.Constraints.Value.SnapRectangle(moved, AtZoom(SnappingSettings.Current, held.Canvas.Projection.Zoom, SnappingRule.All), visible,
                    out SnappingAction? horizontal, out SnappingAction? vertical);
                return (horizontal, vertical);
            }

            held.Canvas.SnapXAction = orthogonal && !horizontal ? SnappingAction.VerticalOrthoAction(start.Center.Round(), visible) : x;
            held.Canvas.SnapYAction = orthogonal && horizontal ? SnappingAction.HorizontalOrthoAction(start.Center.Round(), visible) : y;
            return moved.Move(held.Canvas.SnapXAction?.ΔX ?? 0f, held.Canvas.SnapYAction?.ΔY ?? 0f);
        }).IfNone(moved);
    }

    private static SnappingSettings AtZoom(SnappingSettings settings, float zoom, SnappingRule rules)
        => zoom is 1f && (settings.Rules & rules) == settings.Rules ? settings
            : new(settings.Rules & rules, settings.VerticalGapSize, settings.HorizontalGapSize,
                int.CreateSaturating(float.Ceiling(settings.EdgeRadius / zoom)), int.CreateSaturating(float.Ceiling(settings.WireRadius / zoom)),
                settings.Feedback, settings.Colour);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record CanvasSnap(Canvas Canvas, Lazy<SnappingConstraints> Constraints) {
    internal static Option<CanvasSnap> For(Canvas canvas, params Guid[] excludes)
        => Optional(canvas.Document).Map(document => new CanvasSnap(canvas, new(() => SnappingConstraints.CreateFromDocument(document, excludes))));
}

internal sealed class ResponseHooks : Responses, IResponsive {
    public Responses Responder => this;
}
