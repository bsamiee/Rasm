using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasNudging {
    extension(Canvas canvas) {
        public IO<Unit> Nudge(IO<bool> enabled)
            => Scopes.Attached(IO.lift(() => new Nudging(canvas, enabled)).Bind(static nudging => nudging.Attached)).OnMainThread;
    }

    private sealed record Gesture(Document Document, Seq<(IDocumentObject Object, PivotAction Prior, PointF Latest)> Rows, HashSet<Keys> Pressed) {
        internal static Gesture Of(Document document)
            => new(document, PlacementRule.Movable(document, toSeq(document.Objects.SelectedObjects)).Map(static row => (row, new PivotAction(row), row.Attributes.Pivot)).Strict(), []);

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

    private sealed class Nudging {
        private readonly Canvas _canvas;
        private readonly IO<bool> _enabled;
        private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
        private readonly ResponseHooks _responder = new();

        internal Nudging(Canvas canvas, IO<bool> enabled) {
            (_canvas, _enabled) = (canvas, enabled);
            _responder.KeyDownHook += Down;
            _responder.KeyUpHook += Up;
            _responder.MouseDownHook += _ => ignore(Session.Run(Release)).Return(Response.Ignored);
            _responder.LostFocus += (_, _) => ignore(Session.Run(End(restore: false)));
            _responder.GotFocus += (_, _) => ignore(Session.Run(when(_gesture.Value.IsNone, IO.lift(() => _canvas.PopFocus(_responder)).Map(unit)).As()));
        }

        internal IO<Unit> Attached
            => from released in Scopes.Released(Release.OnMainThread)
               from changed in CanvasEvents.DocumentChanged(_canvas).Within(_ => Release)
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
    }

    private static Option<SizeF> Direction(Keys key)
        => key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };
}
