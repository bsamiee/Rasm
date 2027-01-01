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
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct CanvasPointer(PointF ContentLocation, PointF ControlLocation, Keys Modifiers, float Pressure) {
    internal static CanvasPointer From(ResponseMouseArgs args) => new(args.ContentLocation, args.ControlLocation, args.Modifiers, args.Pressure);

    internal CanvasPointer At(Option<FlexControl> host)
        => host.Fold(this, static (point, held) => point with {
            ContentLocation = held.Map(point.ControlLocation, CoordinateSystem.Control, CoordinateSystem.Content),
        });
}

file closed record DragPhase {
    public sealed record Idle(bool Pending) : DragPhase;
    public sealed record Held(CanvasDrag Drag, Option<FlexControl> Host, CanvasPointer Last, bool Moved, bool Snapping) : DragPhase {
        internal Option<Canvas> Canvas { get; } = Host.Bind(static control => Optional(control as Canvas));
        internal IO<Unit> Clear => IO.lift(() => Canvas.Iter(static canvas => {
            (canvas.SnapXAction, canvas.SnapYAction) = (null, null);
            canvas.ScheduleRedraw();
        }));
    }

    internal static DragPhase Rest { get; } = new Idle(Pending: false);
}

public sealed record CanvasDrag(Func<CanvasPointer, IO<Unit>> Move, IO<Unit> Restore) {
    public IO<Unit> Commit { get; init; } = unitIO;

    // --- [CAPTURE]

    public static IO<Unit> Attach(FlexControl control, IResponsive target, Func<CanvasPointer, Option<CanvasDrag>> begin)
        => Scopes.Attached(
            from known in IO.lift(() => control.ResponsivesForwards.Contains(target))
            from registered in unless(known, Scopes.Acquired(IO.lift(() => control.RegisterIResponsive(target)),
                _ => IO.lift(() => control.UnregisterIResponsive(target)).OnMainThread)).As()
            from capture in Scopes.Acquired(IO.lift(() => Capture(target.Responder, () => control, begin)), static held => IO.lift(held.Detach).OnMainThread)
            let cancel = IO.lift(() => capture.Cancel() is Response.Release)
                .Bind(released => when(released, IO.lift(() => control.PopFocus(target)).Map(unit)).As())
            from cancelled in Scopes.Released(cancel.OnMainThread)
            from switched in Optional(control as Canvas).Traverse(canvas => CanvasOperations.Leaving(canvas).Within(_ => cancel)).As()
            from lost in HostEvent.Of<EventArgs>(handler => control.LostFocus += handler, handler => control.LostFocus -= handler).Within(_ => cancel)
            select unit).OnMainThread;

    internal static (Func<Response> Cancel, Action Detach) Capture(Responses responder, Func<FlexControl?> control, Func<CanvasPointer, Option<CanvasDrag>> begin) {
        Atom<DragPhase> phase = Atom(DragPhase.Rest);

        Response Enter(DragPhase next, Func<Response> then) => ignore(phase.Swap(_ => next)).Return(then());

        Response Finish(bool commit = false, bool defer = false)
            => phase.Value switch {
                DragPhase.Idle { Pending: true } when !defer => Enter(DragPhase.Rest, static () => Response.Release),
                DragPhase.Idle => Response.Ignored,
                DragPhase.Held held => Enter(defer && responder.HasFocus ? new DragPhase.Idle(Pending: true) : DragPhase.Rest, () => ignore(Session.Run(
                    IO.lift(() => held.Host.Iter(host => host.ProjectionChanged -= Projected))
                    >> (commit ? Scopes.Restoring(held.Drag.Commit, held.Drag.Restore) : held.Drag.Restore).Ensuring(held.Clear))).Return(Response.Release)),
            };

        Response Update(CanvasPointer sample, bool force = false, bool releasing = false) {
            if (phase.Value is not DragPhase.Held held) return Finish();
            bool changed = sample.ContentLocation != held.Last.ContentLocation || (!releasing && sample.Pressure != held.Last.Pressure);
            return Enter(held with { Last = sample, Moved = changed || held.Moved }, () =>
                changed || (held.Moved && (force || sample.Modifiers != held.Last.Modifiers))
                    ? Session.Run(IO.lift(() => held.Drag.Move(sample)).Flatten()).Match(
                        Succ: _ => held.Canvas.Iter(static canvas => canvas.ScheduleRedraw()).Return(Response.Handled),
                        Fail: _ => Finish())
                    : Response.Handled);
        }

        Response Press(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Held, _) => Response.Handled,
                (DragPhase.Idle { Pending: false }, MouseButtons.Primary) => Grab(CanvasPointer.From(args), Optional(control())),
                (DragPhase.Idle, _) => Finish(),
            };

        Response Grab(CanvasPointer press, Option<FlexControl> host)
            => Session.Run(IO.lift(() => begin(press))).IfFail(Option<CanvasDrag>.None)
                .Map(drag => Enter(new DragPhase.Held(drag, host, press, Moved: false, Snapping: false),
                    () => host.Iter(held => held.ProjectionChanged += Projected).Return(Response.Capture))).IfNone(Response.Ignored);

        Response Drag(ResponseMouseArgs args)
            => args.Buttons.HasFlag(MouseButtons.Primary) ? Update(CanvasPointer.From(args)) : Response.Ignored;

        Response Release(ResponseMouseArgs args)
            => (phase.Value, args.Buttons) switch {
                (DragPhase.Idle, _) => Finish(),
                (DragPhase.Held, MouseButtons.Primary or MouseButtons.None) => Update(CanvasPointer.From(args), releasing: true) switch {
                    Response.Release => Response.Release,
                    _ => Finish(commit: true),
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

        Response Key(KeyEventArgs args) {
            bool down = args.KeyEventType is KeyEventType.KeyDown;
            return (phase.Value, args.Key) switch {
                (DragPhase.Idle, _) => Finish(),
                (DragPhase.Held, Keys.Escape) when down => Finish(),
                (DragPhase.Held held, Keys.S) when held.Canvas.IsSome => Enter(held with { Snapping = down }, () =>
                    !held.Snapping && down && args.Modifiers is Keys.None
                        ? ignore(Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value).Return(Update(held.Last.At(held.Host), force: true))
                        : Response.Handled),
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
        }

        Response Text(TextInputEventArgs args) => phase.Value is DragPhase.Held ? Response.Handled : Finish();
        void Lost(object? sender, EventArgs args) => _ = Finish();

        responder.MouseDownHook += Press;
        responder.MouseDragHook += Drag;
        responder.MouseUpHook += Release;
        responder.KeyDownHook += Key;
        responder.KeyUpHook += Key;
        responder.TextInputHook += Text;
        responder.LostFocus += Lost;
        return (() => Finish(defer: true), () => {
            responder.MouseDownHook -= Press;
            responder.MouseDragHook -= Drag;
            responder.MouseUpHook -= Release;
            responder.KeyDownHook -= Key;
            responder.KeyUpHook -= Key;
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
        => Scopes.Attached(IO.lift(() => {
            ResponseHooks region = new() { RegionBoundary = bounds };
            Padding BandsAtZoom() => Bands(minimum, maximum, control.Projection.Zoom);
            ResizingFrame Current() => new(region.RegionBoundary, minimum, maximum);
            region.MouseOverHook += args => control.Cursor = Current().CursorAt(args.ContentLocation, BandsAtZoom()) ?? Cursors.Default;
            region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
            return Scopes.Released(IO.lift(() => control.Cursor = Cursors.Default).Map(unit).OnMainThread) >> Attach(control, region, Grab);

            IO<Unit> Show(RectangleF next) => IO.lift(() => region.RegionBoundary != next).Bind(changed => when(changed,
                IO.lift(() => region.RegionBoundary = next).Bind(placed).Ensuring(IO.lift(region.OnRedrawRequired))).As());

            Option<CanvasDrag> Grab(CanvasPointer press) {
                ResizingFrame frame = Current();
                RectangleF start = frame.Original;
                PointF point = press.ContentLocation;
                bool sizing = frame.Begin(point, BandsAtZoom());
                Option<CanvasSnap> snapping = Optional(control as Canvas).Bind(canvas => CanvasSnap.For(canvas, excludes));
                return Conversions.Present(sizing || start.Contains(point), new CanvasDrag(
                    sample => IO.lift(() => sizing ? Resized(snapping, frame, point, sample)
                        : Moved(snapping, start, point.SizeTo(sample.ContentLocation), sample.Modifiers)).Bind(Show),
                    Show(start)) {
                    Commit = committed.Map(commit => IO.lift(() => region.RegionBoundary).Bind(end => when(end != start, commit(start, end)).As())).IfNone(unitIO),
                });
            }
        }).Flatten()).OnMainThread;

    // --- [SNAPPING]

    internal static RectangleF Resized(Option<CanvasSnap> snapping, ResizingFrame frame, PointF origin, CanvasPointer sample) {
        RectangleF bounds = Continued(sample.ContentLocation);
        return snapping.Map(held => held.Shown(axis => CanvasSnap.Snapping(sample.Modifiers) ? held.Edged(frame, bounds, axis) : None) switch {
            [] => bounds,
            var snaps => Continued(snaps.Fold(sample.ContentLocation, (target, row) => {
                float edge = row.Axis.Sides(frame).Low ? 0f : 1f;
                return row.Axis.WithCoordinate(target, row.Axis.Coordinate(origin) + row.Axis.Delta(row.Action)
                    + (row.Axis.Edge(bounds, edge) - row.Axis.Edge(frame.Original, edge)));
            })),
        }).IfNone(bounds);

        RectangleF Continued(PointF point) {
            frame.Continue(point);
            return frame.Resized;
        }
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

internal sealed class CanvasNudging(Canvas canvas, IO<bool> enabled) : Responses, IResponsive {
    private sealed record Gesture(Document Document, Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> Rows, HashSet<Keys> Pressed) {
        private Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> Held => Rows.Filter(row => Owns(row.Object, row.Latest)).Strict();

        internal static Gesture Of(Document document)
            => new(document, ObjectPlacement.Movable(document, toSeq(document.Objects.SelectedObjects)).Map(static row => (row, new PivotAction(row), row.Attributes.Pivot)).Strict(), []);

        private bool Owns(IDocumentObject item, PointF position) => ReferenceEquals(item.Document, Document) && item.Attributes.Pivot == position;

        internal IO<Option<Gesture>> Step(SizeF offset, Keys key)
            => Held.Traverse(row => IO.lift(() => (row.Object, row.Prior, Latest: Placed(row.Object.Attributes, row.Latest + offset)))).As()
                .Map(moved => Conversions.Present(!moved.IsEmpty, this with { Rows = moved, Pressed = Pressed.TryAdd(key) }));

        internal IO<Unit> Ended(bool restore, Canvas canvas) {
            Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> changed = Held.Filter(static row => row.Latest != row.Prior.Pivot).Strict();
            IO<Unit> original = IO.lift(() => (this with { Rows = changed }).Held)
                .Bind(static rows => rows.IterM(static row => IO.lift(() => row.Object.Attributes.Pivot = row.Prior.Pivot).Map(unit))) >> IO.lift(canvas.Invalidate);
            return (restore, changed.Count) switch {
                (_, 0) => unitIO,
                (true, _) => original,
                (false, var count) => Scopes.Restoring(Document.Edit(("Nudge", count is 1 ? "Object" : "Objects"),
                    DocumentEdit.Of((_, actions) => IO.lift(() => changed.Iter(row => actions.Add(row.Prior))))).Map(unit), original),
            };
        }

        private static PointF Placed(IAttributes attributes, PointF pivot) {
            attributes.Pivot = pivot;
            return attributes.Pivot;
        }
    }

    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);

    Responses IResponsive.Responder => this;

    internal IO<Unit> Attached
        => from released in Scopes.Released(Release.OnMainThread)
           from changed in CanvasOperations.Leaving(canvas).Within(_ => Release)
           from started in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
               .Choose(static args => Direction(args.Key).Filter(_ => !args.Handled).Map(direction => (Args: args, Direction: direction)))
               .Within(key => Moved(key.Args, key.Direction))
           from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler).Within(_ => Release)
           from left in HostEvent.Of(handler => LostFocus += handler, handler => LostFocus -= handler).Within(_ => End(restore: false))
           from entered in HostEvent.Of(handler => GotFocus += handler, handler => GotFocus -= handler)
               .Within(_ => when(_gesture.Value.IsNone, IO.lift(() => canvas.PopFocus(this)).Map(unit)).As())
           select unit;

    private IO<Unit> Release => End(restore: false).Ensuring(IO.lift(() => canvas.PopFocus(this)).Map(unit));

    private IO<Unit> End(bool restore) => _gesture.Exchange(static _ => None).Bind(prior => prior.Map(nudge => nudge.Ended(restore, canvas)).IfNone(unitIO));
    private static Response Finish(IO<Unit> effect) => ignore(Session.Run(effect)).Return(Response.Release);

    public override Response MouseDown(ResponseMouseArgs e) => ignore(Session.Run(Release)).Return(Response.Ignored);

    public override Response KeyDown(KeyEventArgs e)
        => e.Key switch {
            Keys.Escape => Finish(End(restore: true)),
            Keys.Delete or Keys.Backspace or Keys.Enter => ignore(Session.Run(Release)).Return(CanvasRestriction.TryDelete(canvas, e) ? Response.Handled : Response.Ignored),
            _ => Direction(e.Key).Map(direction => ignore(Session.Run(Moved(e, direction))).Return(e.Handled ? Response.Handled : Response.Ignored)).IfNone(Response.Ignored),
        };

    public override Response KeyUp(KeyEventArgs e) {
        (Option<Gesture> held, Option<Gesture> rest) = atomic(() => (_gesture.Value,
            _gesture.Swap(gesture => gesture.Map(nudge => nudge with { Pressed = nudge.Pressed.Remove(e.Key) }))));
        return (held.Exists(nudge => nudge.Pressed.Contains(e.Key)), rest.Exists(static nudge => !nudge.Pressed.IsEmpty)) switch {
            (false, _) => Response.Ignored,
            (true, true) => Response.Handled,
            (true, false) => Finish(End(restore: false)),
        };
    }

    private IO<Unit> Moved(KeyEventArgs args, SizeF direction)
        => from allowed in enabled
           from input in IO.lift(() =>
               from document in Optional(canvas.Document)
               where allowed && !args.Handled && args.Modifiers is Keys.None or Keys.Shift && canvas.AllowedActions.AllowDrag
               select (Offset: Offset(direction, args.Modifiers), Nudge: _gesture.Value.Filter(active => ReferenceEquals(active.Document, document))
                   .IfNone(() => Gesture.Of(document))))
           from stepped in input.Traverse(row => row.Nudge.Step(row.Offset, args.Key)).As()
           from shown in stepped.Bind(static next => next).Traverse(next => _gesture.Exchange(_ => Some(next))
               >> IO.lift(() => args.Handled = true)
               >> IO.lift(() => canvas.PushFocus(this))
               >> IO.lift(canvas.Invalidate)).As()
           select unit;

    private SizeF Offset(SizeF direction, Keys modifiers)
        => (modifiers, SnappingSettings.Current) switch {
            (Keys.Shift, { } settings) => direction * new SizeF(settings.HorizontalGapSize, settings.VerticalGapSize),
            _ => direction / canvas.Projection.Zoom,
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
