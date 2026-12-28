using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct CanvasPointer(PointF ContentLocation, PointF ControlLocation, Keys Modifiers, float Pressure) {
    internal static CanvasPointer From(ResponseMouseArgs args) => new(args.ContentLocation, args.ControlLocation, args.Modifiers, args.Pressure);

    internal CanvasPointer At(Option<FlexControl> host)
        => host.ValueUnsafe() is { } held
            ? this with { ContentLocation = held.Map(ControlLocation, CoordinateSystem.Control, CoordinateSystem.Content) }
            : this;
}

file closed record DragPhase {
    public sealed record Idle(bool Pending) : DragPhase;

    public sealed record Held(CanvasDrag Drag, Option<FlexControl> Host, CanvasPointer Last, bool Moved, bool Snapping) : DragPhase;

    internal static DragPhase Rest { get; } = new Idle(Pending: false);
}

public sealed record CanvasDrag(Func<CanvasPointer, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = unitIO;

    // --- [CAPTURE]

    public static IO<Unit> Attach(FlexControl control, IResponsive target, Func<CanvasPointer, Option<CanvasDrag>> begin)
        => (from known in IO.lift(() => control.ResponsivesForwards.Contains(target))
            from registered in unless(known, Scopes.Acquired(IO.lift(() => control.RegisterIResponsive(target)),
                _ => IO.lift(() => control.UnregisterIResponsive(target)).OnMainThread)).As()
            from capture in Scopes.Acquired(IO.lift(() => Capture(target.Responder, () => control, begin)), static held => IO.lift(held.Detach).OnMainThread)
            let cancel = IO.lift(() => capture.Cancel() is Response.Release)
                .Bind(released => when(released, IO.lift(() => control.PopFocus(target)).Map(unit)).As())
            from cancelled in Scopes.Released(cancel.OnMainThread)
            from switched in Optional(control as Canvas).Traverse(canvas => CanvasOperations.DocumentChanged(canvas).Within(_ => cancel)).As()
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

        Response Update(CanvasPointer sample, bool force = false, bool releasing = false) {
            return phase.Value switch {
                DragPhase.Idle => Settle(),
                DragPhase.Held held => Advance(held, sample.ContentLocation != held.Last.ContentLocation || (!releasing && sample.Pressure != held.Last.Pressure)),
            };

            Response Advance(DragPhase.Held held, bool changed)
                => Enter(held with { Last = sample, Moved = changed || held.Moved }, () =>
                    (changed || held.Moved) && (changed || force || sample.Modifiers != held.Last.Modifiers)
                        ? Session.Run(IO.lift(() => held.Drag.Move(sample)).Flatten()).Match(
                            Succ: _ => CanvasSnap.Redrawn(held.Host).Return(Response.Handled),
                            Fail: _ => Cancel())
                        : Response.Handled);
        }

        Response Press(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Held, _) => Response.Handled,
                (DragPhase.Idle { Pending: true }, _) => Settle(),
                (DragPhase.Idle, MouseButtons.Primary) => Grab(CanvasPointer.From(args), Optional(control())),
                (DragPhase.Idle, _) => Response.Ignored,
            };

        Response Grab(CanvasPointer press, Option<FlexControl> host)
            => Session.Run(IO.lift(() => begin(press))).IfFail(Option<CanvasDrag>.None)
                .Map(drag => Enter(new DragPhase.Held(drag, host, press, Moved: false, Snapping: false),
                    () => host.Iter(held => held.ProjectionChanged += Projected).Return(Response.Capture))).IfNone(Response.Ignored);

        Response Drag(ResponseMouseArgs args)
            => args.Buttons.HasFlag(MouseButtons.Primary) ? Update(CanvasPointer.From(args)) : Response.Ignored;

        Response Release(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Idle, _) => Settle(),
                (DragPhase.Held, MouseButtons.Primary or MouseButtons.None) => Update(CanvasPointer.From(args), releasing: true) switch {
                    Response.Release => Response.Release,
                    _ => Finish(static drag => drag.Commit | @catch(error => drag.Restore >> IO.fail<Unit>(error))),
                },
                (DragPhase.Held, _) => Response.Handled,
            };

        void Projected(object? sender, ProjectionChangedEventArgs args)
            => _ = phase.Value switch {
                DragPhase.Held { Moved: true } held when sender is FlexControl host && Update(held.Last.At(held.Host), force: true) is Response.Release
                    => Enter(new DragPhase.Idle(Pending: responder.HasFocus), () => Optional(host.FocusObject)
                        .Filter(current => ReferenceEquals(current.Responder, responder)).Iter(host.PopFocus).Return(Response.Release)),
                DragPhase.Held or DragPhase.Idle => Response.Ignored,
            };

        Response Key(KeyEventArgs args, bool down)
            => (phase.Value, args.Key) switch {
                (DragPhase.Idle, _) => Settle(),
                (DragPhase.Held, Keys.Escape) when down => Cancel(),
                (DragPhase.Held held, Keys.S) when held.Host.Exists(static host => host is Canvas) =>
                    Enter(held with { Snapping = down }, () => (!held.Snapping && down && args.Modifiers is Keys.None) switch {
                        true => ignore(Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value)
                            .Return(Update(held.Last.At(held.Host), force: true)),
                        false => Response.Handled,
                    }),
                (DragPhase.Held held, var key) => (key switch {
                    Keys.LeftShift or Keys.RightShift => Keys.Shift,
                    Keys.LeftControl or Keys.RightControl => Keys.Control,
                    Keys.LeftAlt or Keys.RightAlt => Keys.Alt,
                    Keys.LeftApplication or Keys.RightApplication => Keys.Application,
                    _ => Keys.None,
                }, held.Moved) switch {
                    (Keys.None, _) or (_, false) => Response.Handled,
                    (var modifier, true) => Update(held.Last.At(held.Host) with { Modifiers = down ? args.Modifiers | modifier : args.Modifiers & ~modifier }),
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

    // --- [FRAMES]

    public static Padding Bands(SizeF minimum, SizeF maximum, float zoom = 1f) {
        int edge = int.CreateSaturating(float.Ceiling(ResizableAttributes<IDocumentObject>.EdgeSize / zoom));
        return new(minimum.Width < maximum.Width ? edge : 0, minimum.Height < maximum.Height ? edge : 0);
    }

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
        return snapping.Map(held => held.Shown(axis => CanvasSnap.Snapping(keys) ? held.Edged(frame, bounds, axis) : None) switch {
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
            SizeF shift = held.Shown(axis => locked.Exists(along => along.Across == axis) ? Some(held.Ortho(start, axis)) : free(axis))
                .Fold(SizeF.Empty, static (total, row) => total + row.Axis.Offset(row.Axis.Delta(row.Action)));
            return moved.Move(shift.Width, shift.Height);
        }).IfNone(moved);
    }
}

internal sealed record CanvasSnap(Canvas Canvas, Lazy<SnappingConstraints> Constraints) {
    internal static Option<CanvasSnap> For(Canvas canvas, params Guid[] excludes)
        => Optional(canvas.Document).Map(document => new CanvasSnap(canvas, new(() => SnappingConstraints.CreateFromDocument(document, excludes))));

    internal static bool Snapping(Keys keys) => Settings.CanvasSnapToObjects.Value && !keys.HasFlag(Keys.Alt);

    internal static Unit Redrawn(Option<FlexControl> host)
        => Optional(host.ValueUnsafe() as Canvas).Iter(static canvas => canvas.ScheduleRedraw());

    internal static IO<Unit> Cleared(Option<FlexControl> host)
        => IO.lift(() => Optional(host.ValueUnsafe() as Canvas).Iter(static canvas => {
            (canvas.SnapXAction, canvas.SnapYAction) = (null, null);
            canvas.ScheduleRedraw();
        }));

    internal Seq<(Orientation Axis, SnappingAction Action)> Shown(Func<Orientation, Option<SnappingAction>> snap) {
        Option<SnappingAction> horizontal = snap(Orientation.Horizontal);
        Option<SnappingAction> vertical = snap(Orientation.Vertical);
        Canvas.SnapXAction = horizontal.ValueUnsafe();
        Canvas.SnapYAction = vertical.ValueUnsafe();
        return [.. horizontal.Map(static action => (Orientation.Horizontal, action)).ToSeq(), .. vertical.Map(static action => (Orientation.Vertical, action)).ToSeq()];
    }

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
        return (low || high) && (SnappingSettings.Current.Rules & rules) is not SnappingRule.None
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

internal sealed class CanvasNudging {
    private sealed record Gesture(Document Document, Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> Rows, HashSet<Keys> Pressed) {
        internal static Gesture Of(Document document)
            => new(document, ObjectPlacement.Movable(document, toSeq(document.Objects.SelectedObjects)).Map(static row => (row, new PivotAction(row), row.Attributes.Pivot)).Strict(), []);

        private bool Owns(IDocumentObject item, PointF position) => ReferenceEquals(item.Document, Document) && item.Attributes.Pivot == position;

        private Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> Held => Rows.Filter(row => Owns(row.Object, row.Latest)).Strict();

        internal IO<Option<Gesture>> Step(SizeF offset, Keys key)
            => Held.Traverse(row => IO.lift(() => (row.Object, row.Prior, Latest: Placed(row.Object.Attributes, row.Latest + offset)))).As()
                .Map(moved => Conversions.Present(!moved.IsEmpty, this with { Rows = moved, Pressed = Pressed.Add(key) }));

        internal IO<Unit> Ended(bool restore, Canvas canvas) {
            Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> changed = Held.Filter(static row => row.Latest != row.Prior.Pivot).Strict();
            IO<Unit> original = IO.lift(() => (this with { Rows = changed }).Held)
                .Bind(static rows => rows.Traverse(static row => IO.lift(() => Placed(row.Object.Attributes, row.Prior.Pivot))).As())
                .Map(unit) >> IO.lift(canvas.Invalidate);
            return (restore, changed.Count) switch {
                (_, 0) => unitIO,
                (true, _) => original,
                (false, var count) => Document.Edit(("Nudge", count is 1 ? "Object" : "Objects"),
                        DocumentEdit.Of((_, actions) => IO.lift(() => changed.Iter(row => actions.Add(row.Prior))))).Map(unit)
                    | @catch(error => original >> IO.fail<Unit>(error)),
            };
        }

        private static PointF Placed(IAttributes attributes, PointF pivot) {
            attributes.Pivot = pivot;
            return attributes.Pivot;
        }
    }

    private readonly Canvas _canvas;
    private readonly IO<bool> _enabled;
    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
    private readonly ResponseHooks _responder = new();

    internal CanvasNudging(Canvas canvas, IO<bool> enabled) {
        (_canvas, _enabled) = (canvas, enabled);
        _responder.KeyDownHook += Down;
        _responder.KeyUpHook += Up;
        _responder.MouseDownHook += _ => ignore(Session.Run(Release)).Return(Response.Ignored);
        _responder.LostFocus += (_, _) => ignore(Session.Run(End(restore: false)));
        _responder.GotFocus += (_, _) => ignore(Session.Run(when(_gesture.Value.IsNone, IO.lift(() => _canvas.PopFocus(_responder)).Map(unit)).As()));
    }

    internal IO<Unit> Attached
        => from released in Scopes.Released(Release.OnMainThread)
           from changed in CanvasOperations.DocumentChanged(_canvas).Within(_ => Release)
           from started in HostEvent.Of<KeyEventArgs>(handler => _canvas.KeyDown += handler, handler => _canvas.KeyDown -= handler)
               .Choose(args => Conversions.Present(!args.Handled && Direction(args.Key).IsSome, args)).Within(Moved)
           from lost in HostEvent.Of<EventArgs>(handler => _canvas.LostFocus += handler, handler => _canvas.LostFocus -= handler).Within(_ => Release)
           select unit;

    private IO<Unit> Release => End(restore: false).Ensuring(IO.lift(() => _canvas.PopFocus(_responder)).Map(unit));

    private IO<Unit> End(bool restore) => _gesture.Exchange(static _ => None).Bind(prior => prior.Traverse(nudge => nudge.Ended(restore, _canvas)).As()).Map(unit);

    private static Response Finish(IO<Unit> effect) => ignore(Session.Run(effect)).Return(Response.Release);

    private Response Down(KeyEventArgs args)
        => (args.Key, Direction(args.Key).IsSome) switch {
            (Keys.Escape, _) => Finish(End(restore: true)),
            (_, true) => ignore(Session.Run(Moved(args))).Return(args.Handled ? Response.Handled : Response.Ignored),
            _ => Response.Ignored,
        };

    private Response Up(KeyEventArgs args) {
        (Option<Gesture> held, Option<Gesture> rest) = atomic(() => (_gesture.Value,
            _gesture.Swap(gesture => gesture.Map(nudge => nudge with { Pressed = nudge.Pressed.Remove(args.Key) }))));
        return (held.Exists(nudge => nudge.Pressed.Contains(args.Key)), rest.Exists(static nudge => !nudge.Pressed.IsEmpty)) switch {
            (false, _) => Response.Ignored,
            (true, true) => Response.Handled,
            (true, false) => Finish(End(restore: false)),
        };
    }

    private IO<Unit> Moved(KeyEventArgs args)
        => from allowed in _enabled
           from input in IO.lift(() =>
               from direction in Direction(args.Key)
               where allowed && !args.Handled && args.Modifiers is Keys.None or Keys.Shift && _canvas.AllowedActions.AllowDrag
               from document in Optional(_canvas.Document)
               select (Offset: Offset(direction, args.Modifiers), Nudge: _gesture.Value.Filter(active => ReferenceEquals(active.Document, document))
                   .IfNone(() => Gesture.Of(document))))
           from stepped in input.Traverse(row => row.Nudge.Step(row.Offset, args.Key)).As()
           from shown in stepped.Bind(static next => next).Traverse(next => _gesture.Exchange(_ => Some(next))
               >> IO.lift(() => args.Handled = true)
               >> unless(ReferenceEquals(_canvas.FocusObject, _responder), IO.lift(() => _canvas.PushFocus(_responder)).Map(unit))
               >> IO.lift(_canvas.Invalidate)).As()
           select unit;

    private SizeF Offset(SizeF direction, Keys modifiers)
        => (modifiers, SnappingSettings.Current) switch {
            (Keys.Shift, { } settings) => direction * new SizeF(settings.HorizontalGapSize, settings.VerticalGapSize),
            _ => direction / _canvas.Projection.Zoom,
        };

    private static Option<SizeF> Direction(Keys key)
        => key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };
}
