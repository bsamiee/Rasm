using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;

namespace Rasm.Grasshopper.UI;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CanvasDrag(Action<PointF> Move, Action Restore) {
    public Option<Action> Commit { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Drags {

    // --- [BANDS]

    public static Padding Bands(SizeF minimum, SizeF maximum) =>
        new(minimum.Width.Equals(maximum.Width) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize, minimum.Height.Equals(maximum.Height) ? 0 : ResizableAttributes<IDocumentObject>.EdgeSize);

    // --- [PROTOCOL]

    extension(Responses responder) {
        public void OnDrag(Func<Canvas?> snapping, Func<PointF, Option<CanvasDrag>> begin) {
            Atom<Option<CanvasDrag>> held = Atom(Option<CanvasDrag>.None);
            responder.MouseDownHook += args => {
                if (args.Buttons is not MouseButtons.Primary) return Response.Ignored;
                Option<CanvasDrag> begun = begin(args.ContentLocation);
                held.Swap(_ => begun);
                return begun.IsSome ? Response.Capture : Response.Ignored;
            };
            responder.MouseDragHook += args => Primary(args).Match(
                Some: drag => {
                    drag.Move(args.ContentLocation);
                    return Response.Handled;
                },
                None: static () => Response.Ignored);
            responder.MouseUpHook += args => Primary(args).Match(Some: drag => Ended(() => drag.Commit.Iter(static commit => commit())), None: static () => Response.Ignored);
            responder.KeyDownHook += args => held.Value.Match(
                Some: drag => (args.Key, args.Modifiers) switch {
                    (Keys.Escape, _) => Ended(drag.Restore),
                    (Keys.S, Keys.None) => Toggled(args),
                    _ => Response.Handled,
                },
                None: static () => Response.Ignored);
            responder.LostFocus += (_, _) => held.Value.Iter(drag => Ended(drag.Restore));

            Option<CanvasDrag> Primary(ResponseMouseArgs args) => held.Value.Filter(_ => args.Buttons is MouseButtons.Primary);

            Response Toggled(KeyEventArgs args) {
                Settings.CanvasSnapToObjects.Value = !Settings.CanvasSnapToObjects.Value;
                args.Handled = true;
                Unsnapped();
                return Response.Handled;
            }

            Response Ended(Action finish) {
                held.Swap(static _ => None);
                Unsnapped();
                finish();
                return Response.Release;
            }

            Unit Unsnapped() => Optional(snapping()).Iter(static canvas => (canvas.SnapXAction, canvas.SnapYAction) = (null, null));
        }
    }
}
