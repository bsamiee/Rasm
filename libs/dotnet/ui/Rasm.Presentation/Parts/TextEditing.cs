using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Presentation.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public sealed record Chord(Bound<Shortcut> Value) : Part {
        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded) => Recording(recorded.Map(held => Appended(held, stroke)).IfNone(stroke));

        internal Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        private (Shortcut.Pressed Chord, Reply Reply) Recording(Shortcut.Pressed chord)
            => (chord, new Reply([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(chord).Reply, _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped))));

        private static Shortcut.Pressed Appended(Shortcut.Pressed held, Shortcut.Pressed stroke) => held with { Then = held.Then.Map(next => Appended(next, stroke)).IfNone(stroke) };
    }

    public sealed record Select(Bound<TextSelection> Selection) : Part {
        public bool Secret { get; init; }

        internal Option<Reply> Spanned(Gesture.Press press, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => {
                TextSelection current = CurrentSelection(text);
                Func<SKPoint, TextSelection> select = Selecting(press, aim.Owner.Bounds.Location + text.Origin, text.Typeset, current);
                return (Spanning(current) with {
                    Step = (_, next) => next is Gesture.Press moved ? Some(select(moved.At)) : None,
                }).Began(press);
            });

        internal bool CanPerform(Act act) => act == Act.SelectAll || (act == Act.Copy && !Secret);

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => gesture switch {
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Select: this, Text: text, perform.Modifiers),
                    @default: static (held, act) => MoveFor(act, held.Modifiers).Bind(move => held.Select.Moved(held.Text, move.Direction, move.Extend)),
                    copy: static held => held.Select.Copied(held.Text),
                    selectAll: static held => held.Select.Spanning(held.Select.CurrentSelection(held.Text)).Stepped(static current => Some(WholeSelection(current.Text)))),
                Gesture.EditText { Command: TextEditCommand.Move move } => Moved(text, move.Direction, move.Extend),
                Gesture.EditText { Command: TextEditCommand.Selection selection } when !Secret
                    => Spanning(CurrentSelection(text)).Stepped(current => Some(selection.Within(current))),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
            });

        private Option<Reply> Moved(LayoutNode.Text text, TextMove direction, bool extend)
            => Spanning(CurrentSelection(text)).Stepped(current =>
                Some(new TextEditorState(current).Move(direction, extend, Some(text.Typeset), text.Frame.Height).Selection));

        private Option<Reply> Copied(LayoutNode.Text text)
            => Secret ? Some(new Reply([], None)) : CurrentSelection(text).Selected switch {
                { Length: > 0 } selected => Some(new Reply([], Some(new Track(static _ => new Reply([], None), static _ => [], static () => []) {
                    Cursor = CursorShape.Text,
                    Lifted = Some(IO.pure<Transfer>(new Transfer.Text(selected))),
                }))),
                _ => None,
            };

        private TextSelection CurrentSelection(LayoutNode.Text text)
            => Selection.Value.Filter(held => string.Equals(held.Text, text.Written.Content, StringComparison.Ordinal))
                .IfNone(() => new TextSelection(text.Written.Content, 0, 0));

        private Tracking<TextSelection> Spanning(TextSelection current)
            => new(current, [Tracking<TextSelection>.Observe(identity, Selection.Write)], CursorShape.Text);

        internal static Func<SKPoint, TextSelection> Selecting(Gesture.Press press, SKPoint origin, Typeset typeset, TextSelection current) {
            TextHit first = typeset.HitTest(press.From - origin);
            int anchor = press.Modifiers.HasFlag(KeyModifiers.Shift) && press.Clicks <= 1 ? current.Anchor : first.Offset;
            return press.Clicks switch {
                <= 1 => point => {
                    TextHit hit = typeset.HitTest(point - origin);
                    return current.WithRange(anchor, hit.Offset, hit.Affinity);
                },
                2 or 3 => Extended(Bounds(first)),
                _ => _ => WholeSelection(current.Text),
            };

            (int Start, int End) Bounds(TextHit hit)
                => press.Clicks is 2 ? TextEditorState.WordBounds(current.Text, hit.IsInside ? hit.OverOffset : hit.Offset, Some(typeset))
                    : TextEditorState.LineBounds(current.Text, hit.Offset, hit.Affinity, Some(typeset));

            Func<SKPoint, TextSelection> Extended((int Start, int End) start)
                => point => {
                    TextHit hit = typeset.HitTest(point - origin);
                    (int low, int high) = Bounds(hit);
                    return hit.Offset >= anchor ? current.WithRange(start.Start, high, CaretAffinity.Trailing) : current.WithRange(start.End, low);
                };
        }

        private static TextSelection WholeSelection(string content) => new(content, 0, content.Length) { Affinity = CaretAffinity.Trailing };

        internal static Option<(TextMove Direction, bool Extend)> MoveFor(Act act, KeyModifiers modifiers) {
            bool extend = modifiers.HasFlag(KeyModifiers.Shift);
            bool word = OperatingSystem.IsMacOS() ? modifiers.HasFlag(KeyModifiers.Option) : modifiers.HasFlag(KeyModifiers.Control);
            bool primary = modifiers.HasFlag(KeyModifiers.Primary);
            return act.SwitchPartially(
                (Extend: extend, Word: word, Primary: primary),
                @default: static (_, _) => Option<(TextMove Direction, bool Extend)>.None,
                left: static held => Some((held.Primary ? TextMove.LineStart : held.Word ? TextMove.WordLeft : TextMove.Left, held.Extend)),
                right: static held => Some((held.Primary ? TextMove.LineEnd : held.Word ? TextMove.WordRight : TextMove.Right, held.Extend)),
                up: static held => Some((held.Primary ? TextMove.DocumentStart : TextMove.Up, held.Extend)),
                down: static held => Some((held.Primary ? TextMove.DocumentEnd : TextMove.Down, held.Extend)),
                pageUp: static held => Some((TextMove.PageUp, held.Extend)),
                pageDown: static held => Some((TextMove.PageDown, held.Extend)),
                home: static held => Some((held.Primary ? TextMove.DocumentStart : TextMove.LineStart, held.Extend)),
                end: static held => Some((held.Primary ? TextMove.DocumentEnd : TextMove.LineEnd, held.Extend)),
                top: static held => Some((TextMove.DocumentStart, held.Extend)),
                bottom: static held => Some((TextMove.DocumentEnd, held.Extend)));
        }
    }

    public sealed record Enter(Bound<string> Text, TextRules Rules) : Part {
        public Option<Bound<TextSelection>> Selection { get; init; }
        public Option<Func<string, IO<Unit>>> Submitted { get; init; }
        public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
        public bool PreserveOnBlur { get; init; }
        internal Option<TextEditorState> Editor { get; init; }

        internal bool CanPerform(Act act)
            => Text.Settable && act.SwitchPartially(
                this,
                @default: static (_, _) => false,
                press: static _ => true,
                confirm: static _ => true,
                cancel: static _ => true,
                delete: static _ => true,
                copy: static held => !held.Rules.Secret,
                cut: static held => !held.Rules.Secret,
                paste: static _ => true,
                selectAll: static _ => true);

        internal Reply Opened(HitTarget aim) => Session(aim, CurrentState, []);

        internal Reply Pressed(Gesture.Press press, HitTarget aim) {
            TextEditorState state = CurrentState.Settle(commit: true, Rules);
            return aim.Owner.Layout.TextNode.Map(node => {
                Func<SKPoint, TextSelection> select = Select.Selecting(press, aim.Owner.Bounds.Location + node.Origin, Drafted(node, state.Selection), state.Selection);
                return Session(aim, state.Navigated(select(press.From)), [], selecting: Some(select));
            }).IfNone(() => Session(aim, state, []));
        }

        internal Option<Reply> Edited(Gesture gesture, HitTarget aim) {
            Key field = new Key.Path(aim.Owner.Path);
            return !Text.Settable ? None : gesture switch {
                Gesture.Typed typed when typed.Field.Exists(target => target != field) => Opened(aim),
                Gesture.Typed { Assigned: true } typed => SubmittedText(aim, TextEditorState.Normalize(typed.Text, Rules), CurrentState, assigned: true),
                Gesture.Typed typed => Inserted(aim, typed),
                Gesture.Composing composing when composing.Field.Exists(target => target != field) => Opened(aim),
                Gesture.Composing composing => Session(aim, CurrentState.Compose(
                    composing.Marked, composing.Replaced, composing.Clauses, composing.Affinity, composing.Revision, Rules).State, []),
                Gesture.EditText { Command: TextEditCommand.Selection } when Rules.Secret => None,
                Gesture.EditText edit => Commanded(aim, edit.Command),
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Enter: this, Aim: aim, perform.Modifiers),
                    @default: static (held, act) => Select.MoveFor(act, held.Modifiers)
                        .Map(move => held.Enter.Commanded(held.Aim, new TextEditCommand.Move(move.Direction, move.Extend))),
                    press: static held => Some(held.Enter.Opened(held.Aim)),
                    confirm: static held => Some(held.Enter.Confirmed(held.Aim)),
                    cancel: static held => Some(held.Enter.CancelledEdit(held.Aim)),
                    delete: static held => Some(held.Enter.Commanded(held.Aim, new TextEditCommand.Delete(Forward: false,
                        ByWord: held.Modifiers.HasFlag(OperatingSystem.IsMacOS() ? KeyModifiers.Option : KeyModifiers.Control),
                        ToLineEnd: OperatingSystem.IsMacOS() && held.Modifiers.HasFlag(KeyModifiers.Primary)))),
                    copy: static held => Some(held.Enter.Copied(held.Aim, cut: false)),
                    cut: static held => Some(held.Enter.Copied(held.Aim, cut: true)),
                    selectAll: static held => Some(held.Enter.Session(held.Aim, held.Enter.CurrentState.SelectAll(held.Enter.Rules), []))),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate => None,
            };
        }

        private Reply Commanded(HitTarget aim, TextEditCommand command) {
            TextEditorState state = CurrentState;
            return command switch {
                TextEditCommand.Move move => EditedDraft((draft, set) => draft.Move(move.Direction, move.Extend, set, aim.Owner.Bounds.Height)),
                TextEditCommand.Selection selection => EditedDraft((draft, _) => draft.Navigated(selection.Within(draft.Selection))),
                TextEditCommand.Delete delete => EditedDraft((draft, set) => draft.Delete(delete.Forward, delete.ByWord, delete.ToLineEnd, set)),
                TextEditCommand.Undo => Preview(aim, state.Undo()),
                TextEditCommand.Redo => Preview(aim, state.Redo()),
                TextEditCommand.Settle settle => Settled(aim, state, settle.Commit),
                TextEditCommand.Suggest suggest => Preview(aim, state.ApplySuggestion(suggest.Text, Rules)),
            };

            Reply EditedDraft(Func<TextEditorState, Option<Typeset>, TextEditorState> change) {
                TextEditorState draft = state.Settle(commit: true, Rules);
                return Preview(aim, state, change(draft, aim.Owner.Layout.TextNode.Map(node => Drafted(node, draft.Selection))));
            }
        }

        private Reply Inserted(HitTarget aim, Gesture.Typed typed) {
            TextEditorState current = CurrentState;
            (TextEditorState next, bool accepted) = typed.Pasted && typed.Revision.ForAll(revision => revision == current.Revision)
                ? current.Settle(commit: true, Rules).Commit(typed.Text, typed.Replaced, None, Rules, typed.Unmark)
                : current.Commit(typed.Text, typed.Replaced, typed.Revision, Rules, typed.Unmark);
            return accepted ? Preview(aim, current, next) : Session(aim, current, []);
        }

        private Reply Preview(HitTarget aim, TextEditorState before, TextEditorState next, Option<IO<Transfer>> lifted = default)
            => Preview(aim, (next, before.IsComposing || !string.Equals(before.Selection.Text, next.Selection.Text, StringComparison.Ordinal)), lifted);

        private Reply Preview(HitTarget aim, (TextEditorState State, bool Changed) step, Option<IO<Transfer>> lifted = default)
            => Session(aim, step.State, step.Changed ? [Text.Write(EditPhase.Preview, step.State.Selection.Text)] : [], lifted: lifted);

        private Reply Settled(HitTarget aim, TextEditorState state, bool commit) {
            TextEditorState next = state.Settle(commit, Rules);
            return Preview(aim, (next, state.IsComposing && commit && !string.Equals(next.Selection.Text, state.BaselineText, StringComparison.Ordinal)));
        }

        private Reply Copied(HitTarget aim, bool cut) {
            TextEditorState state = CurrentState;
            TextEditorState draft = cut && !Rules.Secret ? state.Settle(commit: true, Rules) : state;
            Option<IO<Transfer>> copied = Rules.Secret || !draft.Selection.HasSelection
                ? None : Some(IO.pure<Transfer>(new Transfer.Text(draft.Selection.Selected)));
            return cut && copied.IsSome
                ? Preview(aim, state, draft.Delete(forward: false, byWord: false, toLineEnd: false, None), copied)
                : Session(aim, state, [], lifted: copied);
        }

        private Reply Confirmed(HitTarget aim) {
            TextEditorState settled = CurrentState.Settle(commit: true, Rules);
            return Rules.Lines > 1 ? Preview(aim, settled.Commit("\n", None, None, Rules)) : SubmittedText(aim, settled.Selection.Text, settled, assigned: false);
        }

        private Reply SubmittedText(HitTarget aim, string text, TextEditorState state, bool assigned) {
            Fin<string> result = TextEditorState.FitsLength(text, Rules)
                ? Text.Domain.Admitted(text).Bind(admitted => Confirm.Map(check => check(admitted, assigned ? None : state.PendingConfirmation)).IfNone(admitted))
                : Fault.Of(PresentationReason.Range, text);
            return result.Match(
                Succ: value => {
                    IO<Unit> write = Text.Write(EditPhase.Commit, value) >> Submitted.Map(submit => submit(value)).IfNone(unitIO);
                    TextSelection selection = new(value) { Affinity = CaretAffinity.Trailing };
                    return Rules.Lines > 1
                        ? Session(aim, TextEditorState.From(selection, revision: state.Revision + 1), [write])
                        : new Reply(Seq(write) + (assigned ? Selection.Map(bound => bound.Write(EditPhase.Commit, selection)).ToSeq() : []), None) { ClearedEntering = true };
                },
                Fail: error => Session(aim, assigned ? state : state with { PendingConfirmation = Some(text), Revision = state.Revision + 1 },
                    [Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], Some(error)));
        }

        private Reply CancelledEdit(HitTarget aim) {
            TextEditorState state = CurrentState;
            return state.IsComposing ? Session(aim, state.CancelComposition(), [])
                : new Reply(PreserveOnBlur ? [Text.Write(EditPhase.Cancel, state.BaselineText)] : [], None) { ClearedEntering = true };
        }

        private TextEditorState CurrentState
            => Editor.Map(held => held.IsComposing ? held : Text.Value.Filter(value => !string.Equals(value, held.Selection.Text, StringComparison.Ordinal))
                    .Map(value => held.Synced(new TextSelection(value))).IfNone(held))
                .IfNone(() => TextEditorState.From(Selection.Bind(static selection => selection.Value).Filter(selection => Text.Value == Some(selection.Text))
                    .IfNone(() => Text.Value.Map(static text => new TextSelection(text)).IfNone(static () => new TextSelection("")))));

        private Reply Session(HitTarget aim, TextEditorState state, Seq<IO<Unit>> effects, Option<Error> refused = default,
            Option<IO<Transfer>> lifted = default, Option<Func<SKPoint, TextSelection>> selecting = default)
            => new(effects + Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq(),
                Some(new Track(moved => Session(aim, moved is Gesture.Press drag
                    ? selecting.Map(select => state.Navigated(select(drag.At))).IfNone(state) : state, [], refused, selecting: selecting),
                    static _ => [], static () => []) {
                    Cursor = CursorShape.Text,
                    Lifted = lifted,
                    Entering = MakeSession(aim, state, refused),
                }));

        private TextSession MakeSession(HitTarget aim, TextEditorState state, Option<Error> refused) {
            TextGeometry geometry = Geometry(aim, state.Selection);
            IO<Unit> settled = state.IsComposing
                ? Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection.Unmarked())).IfNone(unitIO)
                : unitIO;
            IO<Unit> cancelled = PreserveOnBlur || !state.Dirty
                ? unitIO
                : Text.Write(EditPhase.Cancel, state.BaselineText);
            return new TextSession(aim.Tree.Pane, new Key.Path(aim.Owner.Path), state.Selection, Rules) {
                Bounds = geometry.FirstVisualLine,
                Geometry = Some(geometry),
                Revision = state.Revision,
                ReadOnly = !Text.Settable,
                CanUndo = state.CanUndo,
                CanRedo = state.CanRedo,
                Refused = refused | Text.Refused,
                Editor = Some(state),
                Cancelled = cancelled,
                Settled = settled,
                PreserveOnBlur = PreserveOnBlur,
            };
        }

        private static Typeset Drafted(LayoutNode.Text text, TextSelection selection) {
            Passage laid = text.Typeset.Paragraph.Passage;
            return !selection.HasMarkedText && string.Equals(text.Typeset.Source.Text, selection.Text, StringComparison.Ordinal)
                ? text.Typeset
                : Typesetting.Composed(laid.Shaping, text.Inner, text.Written with { Spans = [selection.Text], Placeholder = None }, Some(selection), laid.Culture).Passage switch {
                    var passage when passage == laid => text.Typeset,
                    var passage => new Paragraph(passage).At(text.Typeset.Width),
                };
        }

        private TextGeometry Geometry(HitTarget aim, TextSelection selection)
            => aim.Owner.Layout.TextNode.Map(node => {
                Typeset set = Drafted(node, selection);
                SKPoint origin = aim.Owner.Bounds.Location + node.Origin;
                return new TextGeometry {
                    SelectionRects = (start, end) => set.SelectionRects(start, end).Map(rect => NodePlace.Absolute(rect, origin)).Strict(),
                    FirstVisualLine = (start, end) => NodePlace.Absolute(set.FirstVisualLineBounds(start, end), origin),
                    CaretAt = (index, affinity) => {
                        CaretGeometry caret = set.CaretAt(index, affinity);
                        return new TextCaret(
                            NodePlace.Absolute(caret.Primary, origin),
                            caret.Secondary.Map(rect => NodePlace.Absolute(rect, origin)),
                            caret.Line,
                            caret.IsRtl,
                            origin.Y + caret.Baseline);
                    },
                    HitTest = panePoint => {
                        TextHit hit = set.HitTest(panePoint - origin);
                        return new TextPointHit(hit.Offset, hit.Trailing, hit.Affinity, hit.Line, hit.IsInside);
                    },
                    CharacterIndexAt = panePoint => !Rules.Secret && set.HitTest(panePoint - origin) is { IsInside: true, OverOffset: var offset } ? Some(offset) : None,
                    LineRange = offset => TextEditorState.LineBounds(selection.Text, offset, selection.Affinity, Some(set)),
                    WordRange = offset => TextEditorState.WordBounds(selection.Text, offset, Some(set)),
                };
            }).IfNone(() => new TextGeometry {
                SelectionRects = (_, _) => [],
                FirstVisualLine = (_, _) => aim.Owner.Bounds,
                CaretAt = (_, _) => new TextCaret(SKRect.Create(aim.Owner.Bounds.Left, aim.Owner.Bounds.Top, 0f, aim.Owner.Bounds.Height),
                    None, 0, IsRtl: false, aim.Owner.Bounds.Bottom),
                HitTest = _ => new TextPointHit(0, Trailing: false, CaretAffinity.Leading, 0, IsInside: false),
                CharacterIndexAt = _ => None,
                LineRange = offset => TextEditorState.LineBounds(selection.Text, offset, selection.Affinity, None),
                WordRange = offset => TextEditorState.WordBounds(selection.Text, offset, None),
            });
    }
}
