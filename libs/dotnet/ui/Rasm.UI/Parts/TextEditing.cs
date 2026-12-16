using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public sealed record Chord(Bound<Shortcut> Value) : Part {
        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded)
            => Recording(recorded.Map(held => Appended(held, stroke)).IfNone(stroke));

        internal Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        private (Shortcut.Pressed Chord, Reply Reply) Recording(Shortcut.Pressed chord)
            => (chord, new Reply([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(chord).Reply, _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped))));

        private static Shortcut.Pressed Appended(Shortcut.Pressed held, Shortcut.Pressed stroke)
            => held with { Then = held.Then.Map(next => Appended(next, stroke)).IfNone(stroke) };
    }

    public sealed record Select(Bound<TextSelection> Selection) : Part {
        internal Option<Reply> Spanned(Gesture.Press press, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => {
                SKPoint origin = aim.Owner.Bounds.Location;
                int anchor = Caret(text, origin, press.From);
                return (Spanning(text) with {
                    Step = (_, next) => next is Gesture.Press moved ? Some(Ranged(text, press.Clicks, anchor, Caret(text, origin, moved.At))) : None,
                }).Began(press);
            });

        internal Option<Reply> Whole(HitTarget aim) => aim.Owner.Layout.TextNode.Bind(text => Spanning(text).Stepped(_ => Some(Whole(text))));

        private Tracking<TextSelection> Spanning(LayoutNode.Text text) {
            TextSelection start = Selection.Value.IfNone(() => new TextSelection(text.Written.Content, 0, 0));
            return new(start, [Tracking<TextSelection>.Observe<TextSelection>(identity, Selection.Write)], CursorShape.Text);
        }

        private static TextSelection Ranged(LayoutNode.Text text, int clicks, int anchor, int at)
            => clicks switch {
                <= 1 => new TextSelection(text.Written.Content, anchor, at),
                2 => Worded(text, int.Min(anchor, at), int.Max(anchor, at)),
                _ => Whole(text),
            };

        private static TextSelection Worded(LayoutNode.Text text, int low, int high) {
            string content = text.Written.Content;
            (int start, int end) = text.Typeset.Source.WordBoundaryIndicies
                .Select(text.Typeset.Source.CodePointToCharacterIndex)
                .TakeUntil(stop => stop > high)
                .Aggregate((Start: 0, End: content.Length), (range, stop) => stop <= low
                    ? (stop, range.End)
                    : (range.Start, stop > high ? stop : range.End));
            return new(content, start, end);
        }

        private static TextSelection Whole(LayoutNode.Text text) => new(text.Written.Content, 0, text.Written.Content.Length);

        private static int Caret(LayoutNode.Text text, SKPoint origin, SKPoint at)
            => text.Typeset.Source.CodePointToCharacterIndex(text.Typeset.HitTest(new SKPoint(at.X
                - origin.X - text.Origin.X, at.Y - origin.Y - text.Origin.Y)).ClosestCodePointIndex);
    }

    public sealed record Enter(Bound<string> Text, TextRules Rules) : Part {
        public Option<Bound<TextSelection>> Selection { get; init; }
        public Option<Func<string, IO<Unit>>> Submitted { get; init; }

        internal Reply Opened(HitTarget aim) {
            TextSelection current = Current;
            return Session(aim, current, [Text.Write(EditPhase.Begin, current.Text)]);
        }

        internal Option<Reply> Edited(Gesture gesture, HitTarget aim)
            => gesture switch {
                Gesture.Typed typed => Some(Inserted(aim, typed.Text, typed.Replaced)),
                Gesture.Composing composing => Some(Session(aim, Current.Composed(composing.Marked, composing.Caret), [])),
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Enter: this, Aim: aim),
                    @default: static (_, _) => Option<Reply>.None,
                    press: static held => Some(held.Enter.Opened(held.Aim)),
                    confirm: static held => held.Enter.Rules.Lines > 1
                        ? Some(held.Enter.Inserted(held.Aim, "\n"))
                        : Some(new Reply([held.Enter.Text.Write(EditPhase.Commit, held.Enter.Current.Text)
                            >> held.Enter.Submitted.Map(submit => submit(held.Enter.Current.Text)).IfNone(unitIO)], None)),
                    cancel: static held => Some(new Reply([held.Enter.Text.Write(EditPhase.Cancel, held.Enter.Current.Text)], None)),
                    selectAll: static held => {
                        TextSelection current = held.Enter.Current;
                        return Some(held.Enter.Session(held.Aim, current with { Anchor = 0, Focus = current.Text.Length }, []));
                    }),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate => None,
            };

        private TextSelection Current
            => Selection.Bind(static selection => selection.Value).Filter(selection => Text.Value == Some(selection.Text))
                .IfNone(() => Text.Value.Map(static text => new TextSelection(text, text.Length, text.Length)).IfNone(() => new TextSelection("", 0, 0)));

        private Reply Inserted(HitTarget aim, string text, Option<(int Start, int End)> replaced = default) {
            TextSelection current = Current;
            TextSelection next = replaced.Map(range => new TextSelection(current.Text, range.Start, range.End)).IfNone(current).Inserted(text);
            return Rules.Length.Exists(most => next.Text.Length > most)
                ? Session(aim, current, [])
                : Session(aim, next, [Text.Write(EditPhase.Preview, next.Text)]);
        }

        private Reply Session(HitTarget aim, TextSelection selection, Seq<IO<Unit>> effects)
            => new(effects + Selection.Map(bound => bound.Write(EditPhase.Preview, selection)).ToSeq(),
                Some(new Track(_ => Session(aim, selection, []), static _ => [], () => [Text.Write(EditPhase.Commit, selection.Text)]) {
                    Cursor = CursorShape.Text,
                    Entering = new TextSession(aim.Tree.Pane, new Key.Path(aim.Owner.Path), selection, Rules) {
                        Bounds = (start, end) => aim.Owner.Layout.TextNode
                            .Map(text => NodePlace.Absolute(SKRect.Union(text.Typeset.Caret(start), text.Typeset.Caret(end)),
                                aim.Owner.Bounds.Location + text.Origin)).IfNone(aim.Owner.Bounds),
                    },
                }));
    }
}
