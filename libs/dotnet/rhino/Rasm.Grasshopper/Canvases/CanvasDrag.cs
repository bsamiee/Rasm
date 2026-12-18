using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct CanvasPointer(PointF ContentLocation, PointF ControlLocation, Keys Modifiers, float Pressure) {
    internal static CanvasPointer From(ResponseMouseArgs args) => new(args.ContentLocation, args.ControlLocation, args.Modifiers, args.Pressure);

    internal CanvasPointer At(Option<FlexControl> host)
        => host.Map(held => this with { ContentLocation = held.Map(ControlLocation, CoordinateSystem.Control, CoordinateSystem.Content) }).IfNone(this);
}

internal closed record DragPhase {
    public sealed record Idle(bool Pending) : DragPhase;

    public sealed record Held(CanvasDrag Drag, Option<FlexControl> Host, CanvasPointer Last, bool Moved, bool Snapping) : DragPhase;

    internal static DragPhase Rest { get; } = new Idle(Pending: false);
}

public sealed record CanvasDrag(Func<CanvasPointer, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = unitIO;

    public static Padding Bands(SizeF minimum, SizeF maximum, float zoom = 1f) {
        int edge = int.CreateSaturating(float.Ceiling(ResizableAttributes<IDocumentObject>.EdgeSize / zoom));
        return new(minimum.Width < maximum.Width ? edge : 0, minimum.Height < maximum.Height ? edge : 0);
    }

    // --- [CAPTURE]

    public static IO<Unit> Attach(FlexControl control, IResponsive target, Func<CanvasPointer, Option<CanvasDrag>> begin)
        => (from known in IO.lift(() => control.ResponsivesForwards.Contains(target))
            from registered in unless(known, Scopes.Acquired(IO.lift(() => control.RegisterIResponsive(target)),
                _ => IO.lift(() => control.UnregisterIResponsive(target)).OnMainThread)).As()
            from capture in Scopes.Acquired(IO.lift(() => Capture(target.Responder, () => control, begin)), static held => IO.lift(held.Detach).OnMainThread)
            let cancel = IO.lift(() => capture.Cancel() is Response.Release)
                .Bind(released => when(released, IO.lift(() => control.PopFocus(target)).Map(unit)).As())
            from cancelled in Scopes.Released(cancel.OnMainThread)
            from switched in Optional(control as Canvas).Traverse(canvas => CanvasEvents.DocumentChanged(canvas).Within(_ => cancel)).As()
            from lost in HostEvent.Of<EventArgs>(handler => control.LostFocus += handler, handler => control.LostFocus -= handler).Within(_ => cancel)
            select unit).OnMainThread;

    internal static (Func<Response> Cancel, Action Detach) Capture(Responses responder, Func<FlexControl?> control, Func<CanvasPointer, Option<CanvasDrag>> begin) {
        Atom<DragPhase> phase = Atom(DragPhase.Rest);

        Response Enter(DragPhase next, Func<Response> then) => ignore(phase.Swap(_ => next)).Return(then());

        Response Settle() => phase.Value is DragPhase.Idle { Pending: true } ? Enter(DragPhase.Rest, static () => Response.Release) : Response.Ignored;

        Response Finish(Func<CanvasDrag, IO<Unit>> end)
            => phase.Value switch {
                DragPhase.Held held => Enter(DragPhase.Rest, () => ignore(Session.Run((
                    IO.lift(() => held.Host.Iter(host => host.ProjectionChanged -= Projected))
                    >> IO.lift(() => end(held.Drag)).Bind(static effect => effect).Ensuring(CanvasSnap.Cleared(held.Host))).As())).Return(Response.Release)),
                DragPhase.Idle => Response.Ignored,
            };

        Response Cancel() => Finish(static drag => drag.Restore);

        Response Abandon()
            => Cancel() switch {
                Response.Release when responder.HasFocus => Enter(new DragPhase.Idle(Pending: true), static () => Response.Release),
                var response => response,
            };

        Response Grab(CanvasDrag drag, CanvasPointer press, Option<FlexControl> host)
            => Enter(new DragPhase.Held(drag, host, press, Moved: false, Snapping: false),
                () => host.Iter(held => held.ProjectionChanged += Projected).Return(Response.Capture));

        Response Advance(DragPhase.Held held, CanvasPointer sample, bool changed, bool force)
            => Enter(held with { Last = sample, Moved = changed || held.Moved }, () => (changed || held.Moved, changed || force || sample.Modifiers != held.Last.Modifiers) switch {
                (true, true) => Session.Run(IO.lift(() => held.Drag.Move(sample)).Bind(static effect => effect)).Match(
                    Succ: _ => CanvasSnap.Redrawn(held.Host).Return(Response.Handled),
                    Fail: _ => Cancel()),
                _ => Response.Handled,
            });

        Response Update(CanvasPointer sample, bool force, bool releasing)
            => phase.Value switch {
                DragPhase.Held held => Advance(held, sample,
                    sample.ContentLocation != held.Last.ContentLocation || (!releasing && sample.Pressure != held.Last.Pressure), force),
                DragPhase.Idle => Settle(),
            };

        Response Press(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Held, _) => Response.Handled,
                (DragPhase.Idle { Pending: true }, _) => Settle(),
                (_, not MouseButtons.Primary) => Response.Ignored,
                _ => Session.Run(IO.lift(() => begin(CanvasPointer.From(args)))).IfFail(Option<CanvasDrag>.None)
                    .Map(drag => Grab(drag, CanvasPointer.From(args), Optional(control()))).IfNone(Response.Ignored),
            };

        Response Drag(ResponseMouseArgs args)
            => args.Buttons.HasFlag(MouseButtons.Primary) ? Update(CanvasPointer.From(args), force: false, releasing: false) : Response.Ignored;

        Response Release(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Idle, _) => Settle(),
                (DragPhase.Held, MouseButtons.Primary or MouseButtons.None) => Update(CanvasPointer.From(args), force: false, releasing: true) switch {
                    Response.Release => Response.Release,
                    _ => Finish(static drag => drag.Commit | @catch(error => drag.Restore >> IO.fail<Unit>(error))),
                },
                _ => Response.Handled,
            };

        Response Reprojected()
            => phase.Value switch {
                DragPhase.Held { Moved: true, Host.IsSome: true } held => Update(held.Last.At(held.Host), force: true, releasing: false) switch {
                    Response.Release => Enter(new DragPhase.Idle(Pending: responder.HasFocus), () => held.Host
                        .Bind(static host => Optional(host.FocusObject).Map(current => (Host: host, Current: current)))
                        .Filter(focus => ReferenceEquals(focus.Current.Responder, responder))
                        .Iter(static focus => focus.Host.PopFocus(focus.Current)).Return(Response.Release)),
                    var response => response,
                },
                _ => Response.Ignored,
            };

        void Projected(object? sender, ProjectionChangedEventArgs args) => _ = Reprojected();

        Response Key(KeyEventArgs args, bool down)
            => (phase.Value, args.Key) switch {
                (DragPhase.Idle, _) => Settle(),
                (DragPhase.Held, Keys.Escape) when down => Cancel(),
                (DragPhase.Held held, Keys.S) when held.Host.Exists(static host => host is Canvas) =>
                    Enter(held with { Snapping = down }, () => (!held.Snapping && down && args.Modifiers == Keys.None) switch {
                        true => ignore(Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value)
                            .Return(Update(held.Last.At(held.Host), force: true, releasing: false)),
                        false => Response.Handled,
                    }),
                (DragPhase.Held held, var key) => (Modifier(key), held.Moved) switch {
                    (Keys.None, _) or (_, false) => Response.Handled,
                    (var modifier, true) => Update(held.Last.At(held.Host) with { Modifiers = down ? args.Modifiers | modifier : args.Modifiers & ~modifier },
                        force: false, releasing: false),
                },
            };

        Response Down(KeyEventArgs args) => Key(args, down: true);
        Response Up(KeyEventArgs args) => Key(args, down: false);
        Response Text(TextInputEventArgs args) => phase.Value is DragPhase.Held ? Response.Handled : Settle();
        void Lost(object? sender, EventArgs args) => _ = phase.Value is DragPhase.Held ? Cancel() : Enter(DragPhase.Rest, static () => Response.Ignored);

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
        }
        );
    }

    private static Keys Modifier(Keys key)
        => key switch {
            Keys.LeftShift or Keys.RightShift => Keys.Shift,
            Keys.LeftControl or Keys.RightControl => Keys.Control,
            Keys.LeftAlt or Keys.RightAlt => Keys.Alt,
            Keys.LeftApplication or Keys.RightApplication => Keys.Application,
            _ => Keys.None,
        };

    // --- [FRAMES]

    public static IO<Unit> Frame(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed,
        Option<Func<RectangleF, RectangleF, IO<Unit>>> committed = default, params Guid[] excludes)
        => (from region in IO.lift(() => Region(control, bounds, minimum, maximum))
            from teardown in Scopes.Released(IO.lift(() => control.Cursor = Cursors.Default).Map(unit).OnMainThread)
            from registered in Attach(control, region, press => Grabbed(control, region, minimum, maximum, Shown(region, placed), committed, excludes, press))
            select unit).OnMainThread;

    private static ResponseHooks Region(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum) {
        ResponseHooks region = new() { RegionBoundary = bounds };
        region.MouseOverHook += args => control.Cursor = new ResizingFrame(region.RegionBoundary, minimum, maximum)
            .CursorAt(args.ContentLocation, Bands(minimum, maximum, control.Projection.Zoom)) ?? Cursors.Default;
        region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
        return region;
    }

    private static Func<RectangleF, IO<Unit>> Shown(ResponseHooks region, Func<RectangleF, IO<Unit>> placed)
        => next => IO.lift(() => region.RegionBoundary != next).Bind(changed => when(changed,
            IO.lift(() => region.RegionBoundary = next).Bind(placed).Ensuring(IO.lift(region.OnRedrawRequired))).As());

    private static Option<CanvasDrag> Grabbed(FlexControl control, ResponseHooks region, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> show,
        Option<Func<RectangleF, RectangleF, IO<Unit>>> committed, Guid[] excludes, CanvasPointer press) {
        RectangleF start = region.RegionBoundary;
        PointF point = press.ContentLocation;
        ResizingFrame frame = new(start, minimum, maximum);
        bool sizing = frame.Begin(point, Bands(minimum, maximum, control.Projection.Zoom));
        Option<CanvasSnap> snapping = Optional(control as Canvas).Bind(canvas => CanvasSnap.For(canvas, excludes));
        return Conversions.Present(sizing || start.Contains(point), new CanvasDrag(
            sample => IO.lift(() => sizing
                ? Resized(snapping, frame, point, sample.ContentLocation, sample.Modifiers)
                : Moved(snapping, start, point.SizeTo(sample.ContentLocation), sample.Modifiers)).Bind(show),
            show(start)) {
            Commit = committed.Map(commit => IO.lift(() => region.RegionBoundary).Bind(end => when(end != start, commit(start, end)).As())).IfNone(unitIO),
        });
    }

    // --- [SNAPPING]

    internal static RectangleF Resized(Option<CanvasSnap> snapping, ResizingFrame frame, PointF origin, PointF point, Keys keys) {
        RectangleF bounds = Continued(frame, point);
        return snapping.Map(held => held.Shown(CanvasSnap.Snapped(axis => CanvasSnap.Snapping(keys) ? held.Edged(frame, bounds, axis) : None)) switch {
            [] => bounds,
            var snaps => Continued(frame, snaps.Fold(point, (target, row) => row.Axis.WithCoordinate(target,
                row.Axis.Coordinate(origin) + row.Axis.Delta(row.Action) + Travel(row.Axis, frame, bounds)))),
        }).IfNone(bounds);
    }

    private static float Travel(Orientation axis, ResizingFrame frame, RectangleF bounds) {
        float side = axis.Sides(frame).Low ? 0f : 1f;
        return axis.Edge(bounds, side) - axis.Edge(frame.Original, side);
    }

    private static RectangleF Continued(ResizingFrame frame, PointF point) {
        frame.Continue(point);
        return frame.Resized;
    }

    private static RectangleF Moved(Option<CanvasSnap> snapping, RectangleF start, SizeF offset, Keys keys) {
        Option<Orientation> locked = Conversions.Present(keys.HasFlag(Keys.Shift),
            float.Abs(offset.Width) > float.Abs(offset.Height) ? Orientation.Horizontal : Orientation.Vertical);
        SizeF step = locked.Map(axis => axis.Along(offset)).IfNone(offset);
        RectangleF moved = start.Move(step.Width, step.Height);
        return snapping.Map(held => {
            Func<Orientation, Option<SnappingAction>> free = CanvasSnap.Snapping(keys) ? held.Snaps(moved, SnappingRule.All) : static _ => None;
            SizeF shift = held.Shown(CanvasSnap.Snapped(axis => locked.Exists(along => along.Across == axis) ? Some(held.Ortho(start, axis)) : free(axis)))
                .Fold(SizeF.Empty, static (total, row) => total + row.Axis.Offset(row.Axis.Delta(row.Action)));
            return moved.Move(shift.Width, shift.Height);
        }).IfNone(moved);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record CanvasSnap(Canvas Canvas, Lazy<SnappingConstraints> Constraints) {
    internal static Option<CanvasSnap> For(Canvas canvas, params Guid[] excludes)
        => Optional(canvas.Document).Map(document => new CanvasSnap(canvas, new(() => SnappingConstraints.CreateFromDocument(document, excludes))));

    internal static bool Snapping(Keys keys) => Settings.CanvasSnapToObjects.Value && !keys.HasFlag(Keys.Alt);

    internal static Seq<(Orientation Axis, SnappingAction Action)> Snapped(Func<Orientation, Option<SnappingAction>> snap)
        => LayoutAxes.All.Choose(axis => snap(axis).Map(action => (axis, action))).Strict();

    internal static Unit Redrawn(Option<FlexControl> host) => Canvases(host).Iter(static canvas => canvas.ScheduleRedraw());

    internal static IO<Unit> Cleared(Option<FlexControl> host)
        => IO.lift(() => Canvases(host).Iter(static canvas => Displayed(canvas, [])).Return(Redrawn(host)));

    private static Option<Canvas> Canvases(Option<FlexControl> host) => host.Bind(static held => Optional(held as Canvas));

    private static Unit Displayed(Canvas canvas, Seq<(Orientation Axis, SnappingAction Action)> snaps) {
        canvas.SnapXAction = Along(snaps, Orientation.Horizontal);
        canvas.SnapYAction = Along(snaps, Orientation.Vertical);
        return unit;
    }

    private static SnappingAction? Along(Seq<(Orientation Axis, SnappingAction Action)> snaps, Orientation axis)
        => snaps.Find(row => row.Axis == axis).Map(static row => row.Action).ValueUnsafe();

    internal Seq<(Orientation Axis, SnappingAction Action)> Shown(Seq<(Orientation Axis, SnappingAction Action)> snaps) => Displayed(Canvas, snaps).Return(snaps);

    internal Func<Orientation, Option<SnappingAction>> Snaps(RectangleF box, SnappingRule rules) {
        Constraints.Value.SnapRectangle(box, AtZoom(SnappingSettings.Current, Canvas.Projection.Zoom, rules), Canvas.VisibleFrame,
            out SnappingAction? horizontal, out SnappingAction? vertical);
        return axis => Optional(axis is Orientation.Horizontal ? horizontal : vertical);
    }

    internal SnappingAction Ortho(RectangleF start, Orientation axis)
        => axis is Orientation.Horizontal
            ? SnappingAction.VerticalOrthoAction(start.Center.Round(), Canvas.VisibleFrame)
            : SnappingAction.HorizontalOrthoAction(start.Center.Round(), Canvas.VisibleFrame);

    internal Option<SnappingAction> Edged(ResizingFrame frame, RectangleF bounds, Orientation axis) {
        (bool low, bool high) = axis.Sides(frame);
        float sign = low ? -1f : 1f;
        SnappingRule rules = axis.Aligning(low ? 0f : 1f).Map(rule => rule | axis.Spacing).IfNone(axis.Spacing);
        RectangleF visible = Canvas.VisibleFrame;
        RectangleF reach = low
            ? axis.Spanning(bounds, axis.Edge(bounds, 0f), float.Max(axis.Edge(bounds, 1f), axis.Edge(visible, 1f)))
            : axis.Spanning(bounds, float.Min(axis.Edge(bounds, 0f), axis.Edge(visible, 0f)), axis.Edge(bounds, 1f));
        return (low || high) && (SnappingSettings.Current.Rules & rules) is not 0
            ? Snaps(reach, rules)(axis).Filter(action => float.FusedMultiplyAdd(sign, axis.Delta(action), axis.Span(bounds)) is var span
                && span >= axis.Extent(frame.MinimumSize) && span <= axis.Extent(frame.MaximumSize))
            : None;
    }

    private static SnappingSettings AtZoom(SnappingSettings settings, float zoom, SnappingRule rules)
        => zoom is 1f && (settings.Rules & rules) == settings.Rules ? settings
            : new(settings.Rules & rules, settings.VerticalGapSize, settings.HorizontalGapSize,
                int.CreateSaturating(float.Ceiling(settings.EdgeRadius / zoom)), int.CreateSaturating(float.Ceiling(settings.WireRadius / zoom)),
                settings.Feedback, settings.Colour);
}

internal sealed class ResponseHooks : Responses, IResponsive {
    public Responses Responder => this;
}
