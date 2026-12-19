using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Parts;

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
                SKPoint origin = aim.Owner.Bounds.Location + text.Origin;
                TextSelection current = CurrentSelection(text);
                TextHit first = text.Typeset.HitTest(press.From - origin);
                int anchor = press.Modifiers.HasFlag(KeyModifiers.Shift) && press.Clicks <= 1
                    ? TextSelection.ClampUtf16(current.Text, current.Anchor)
                    : first.Offset;
                return (Spanning(text) with {
                    Step = (_, next) => next is Gesture.Press moved
                        ? Some(Ranged(text.Written.Content, text.Typeset, press.Clicks, anchor, text.Typeset.HitTest(moved.At - origin)))
                        : None,
                }).Began(press);
            });

        internal Option<Reply> Whole(HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => Spanning(text).Stepped(_ => Some(WholeSelection(text.Written.Content))));

        internal bool CanPerform(Act act)
            => act == Act.SelectAll || (act == Act.Copy && !Secret);

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => gesture switch {
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Select: this, Text: text, Aim: aim, perform.Modifiers),
                    @default: static (held, act) => act.Toward.Bind(_ => MoveFor(act, held.Modifiers))
                        .Bind(move => held.Select.Moved(held.Text, move.Direction, move.Extend)),
                    selectAll: static held => held.Select.Whole(held.Aim),
                    copy: static held => held.Select.Copied(held.Text)),
                Gesture.EditText { Command: TextEditCommand.Move move } => Moved(text, move.Direction, move.Extend),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
            });

        private Option<Reply> Moved(LayoutNode.Text text, TextMove direction, bool extend) {
            TextEditorState next = TextEditorState.From(CurrentSelection(text))
                .Move(direction, extend, Some(text.Typeset), s_readOnlyRules);
            return Spanning(text).Stepped(_ => Some(next.Selection));
        }

        private Option<Reply> Copied(LayoutNode.Text text) {
            if (Secret) return Some(new Reply([], None));
            string selected = CurrentSelection(text).Selected;
            return selected.Length > 0
                ? Some(new Reply([], Some(new Track(static _ => new Reply([], None), static _ => [], static () => []) {
                    Cursor = CursorShape.Text,
                    Lifted = Some(IO.pure<Transfer>(new Transfer.Text(selected))),
                })))
                : None;
        }

        private TextSelection CurrentSelection(LayoutNode.Text text)
            => Selection.Value.Filter(held => string.Equals(held.Text, text.Written.Content, StringComparison.Ordinal))
                .IfNone(() => new TextSelection(text.Written.Content, 0, 0));

        private Tracking<TextSelection> Spanning(LayoutNode.Text text)
            => new(CurrentSelection(text), [Tracking<TextSelection>.Observe(identity, Selection.Write)], CursorShape.Text);

        internal static TextSelection Ranged(string content, Typeset typeset, int clicks, int anchor, TextHit hit)
            => clicks switch {
                <= 1 => new TextSelection(content, anchor, hit.Offset) { Affinity = hit.Affinity },
                2 => WordSelection(content, typeset, anchor, hit.Offset),
                3 => LineSelection(content, typeset, anchor, hit.Offset, hit.Affinity),
                _ => WholeSelection(content),
            };

        private static TextSelection WordSelection(string content, Typeset typeset, int anchor, int offset) {
            (int aStart, int aEnd) = TextEditorState.WordBounds(content, anchor, Some(typeset));
            (int bStart, int bEnd) = TextEditorState.WordBounds(content, offset, Some(typeset));
            return offset >= anchor
                ? new TextSelection(content, aStart, bEnd) { Affinity = CaretAffinity.Trailing }
                : new TextSelection(content, aEnd, bStart) { Affinity = CaretAffinity.Leading };
        }

        private static TextSelection LineSelection(string content, Typeset typeset, int anchor, int offset, CaretAffinity affinity) {
            (int aStart, int aEnd) = TextEditorState.LineBounds(content, anchor, affinity, Some(typeset));
            (int bStart, int bEnd) = TextEditorState.LineBounds(content, offset, affinity, Some(typeset));
            return offset >= anchor
                ? new TextSelection(content, aStart, bEnd) { Affinity = CaretAffinity.Trailing }
                : new TextSelection(content, aEnd, bStart) { Affinity = CaretAffinity.Leading };
        }

        private static TextSelection WholeSelection(string content) => new(content, 0, content.Length) { Affinity = CaretAffinity.Trailing };

        private static readonly TextRules s_readOnlyRules = new() { Lines = int.MaxValue };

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
                selectAll: static _ => true,
                copy: static held => !held.Rules.Secret,
                cut: static held => !held.Rules.Secret,
                paste: static _ => true);

        internal Reply Opened(HitTarget aim) => Session(aim, CurrentState, []);

        internal Reply Pressed(Gesture.Press press, HitTarget aim) {
            TextEditorState baseState = CurrentState.Settle(commit: true, Rules);
            Option<LayoutNode.Text> textNode = aim.Owner.Layout.TextNode;
            Option<Typeset> drafted = textNode.Map(node => Drafted(node, baseState.Selection));
            TextEditorState startState = (from node in textNode
                                          from set in drafted
                                          let origin = aim.Owner.Bounds.Location + node.Origin
                                          let hit = set.HitTest(press.From - origin)
                                          let anchor = press.Modifiers.HasFlag(KeyModifiers.Shift) && press.Clicks <= 1
                                              ? TextSelection.ClampUtf16(baseState.Selection.Text, baseState.Selection.Anchor)
                                              : hit.Offset
                                          let chosen = Select.Ranged(baseState.Selection.Text, set, press.Clicks, anchor, hit)
                                          select baseState.SelectRange(chosen.Anchor, chosen.Focus, chosen.Affinity, Rules))
                .IfNone(baseState);
            int dragAnchor = startState.Selection.Anchor;
            return DragReply(aim, startState, press.Clicks, dragAnchor, []);
        }

        private Reply DragReply(HitTarget aim, TextEditorState state, int clicks, int dragAnchor, Seq<IO<Unit>> effects) {
            TextSession session = MakeSession(aim, state, None);
            Seq<IO<Unit>> emitted = effects + Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq();
            return new Reply(emitted, Some(new Track(
                moved => moved is Gesture.Press drag
                    ? (from node in aim.Owner.Layout.TextNode
                       let set = Drafted(node, state.Selection)
                       let origin = aim.Owner.Bounds.Location + node.Origin
                       let hit = set.HitTest(drag.At - origin)
                       let chosen = Select.Ranged(state.Selection.Text, set, clicks, dragAnchor, hit)
                       let next = state.SelectRange(chosen.Anchor, chosen.Focus, chosen.Affinity, Rules)
                       select DragReply(aim, next, clicks, dragAnchor, [])).IfNone(() => DragReply(aim, state, clicks, dragAnchor, []))
                    : DragReply(aim, state, clicks, dragAnchor, []),
                static _ => [],
                static () => []) {
                Cursor = CursorShape.Text,
                Entering = session,
            }));
        }

        internal Option<Reply> Edited(Gesture gesture, HitTarget aim) {
            if (!Text.Settable) return None;
            Key field = new Key.Path(aim.Owner.Path);
            return gesture switch {
                Gesture.Typed typed when typed.Field.Exists(target => target != field) => Some(Session(aim, CurrentState, [])),
                Gesture.Typed typed when typed.Assigned => Some(Assigned(aim, typed.Text)),
                Gesture.Typed typed => Some(Inserted(aim, typed.Text, typed.Replaced, typed.Revision, typed.Unmark, typed.Pasted)),
                Gesture.Composing composing when composing.Field.Exists(target => target != field) => Some(Session(aim, CurrentState, [])),
                Gesture.Composing composing => Some(Composed(aim, composing)),
                Gesture.EditText edit => Some(Commanded(aim, edit.Command)),
                Gesture.Perform perform => Performed(aim, perform),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate => None,
            };
        }

        private Option<Reply> Performed(HitTarget aim, Gesture.Perform perform)
            => perform.Act.SwitchPartially(
                (Enter: this, Aim: aim, perform.Modifiers),
                @default: static (held, act) => Select.MoveFor(act, held.Modifiers)
                    .Map(move => held.Enter.Commanded(held.Aim, new TextEditCommand.Move(move.Direction, move.Extend))),
                press: static held => Some(held.Enter.Opened(held.Aim)),
                confirm: static held => Some(held.Enter.Confirmed(held.Aim)),
                cancel: static held => Some(held.Enter.CancelledEdit(held.Aim)),
                delete: static held => Some(held.Enter.Commanded(held.Aim,
                    new TextEditCommand.Delete(Forward: false,
                        ByWord: OperatingSystem.IsMacOS() ? held.Modifiers.HasFlag(KeyModifiers.Option) : held.Modifiers.HasFlag(KeyModifiers.Control),
                        ToLineEnd: OperatingSystem.IsMacOS() && held.Modifiers.HasFlag(KeyModifiers.Primary)))),
                copy: static held => Some(held.Enter.Copied(held.Aim, cut: false)),
                cut: static held => Some(held.Enter.Copied(held.Aim, cut: true)),
                selectAll: static held => Some(held.Enter.Session(held.Aim, held.Enter.CurrentState.SelectAll(held.Enter.Rules), [])));

        private Reply Commanded(HitTarget aim, TextEditCommand command) {
            TextEditorState state = CurrentState;
            Option<Typeset> typeset = DraftedFor(aim, state.Selection);
            int pageLines = PageLines(aim, typeset);
            return command switch {
                TextEditCommand.Move move => Session(aim, state.Move(move.Direction, move.Extend, typeset, Rules, pageLines), []),
                TextEditCommand.Delete delete => Deleted(aim, state, delete, typeset),
                TextEditCommand.Undo => Undone(aim, state.Undo()),
                TextEditCommand.Redo => Undone(aim, state.Redo()),
                TextEditCommand.Settle settle => SettledReply(aim, state, settle.Commit),
                TextEditCommand.Suggest suggest => Suggested(aim, state, suggest.Text),
            };
        }

        private Reply Composed(HitTarget aim, Gesture.Composing composing) {
            (TextEditorState next, bool changed) = CurrentState.Compose(
                composing.Marked, composing.Replaced, composing.Clauses, composing.Affinity, composing.Revision, Rules);
            return Session(aim, changed ? next : CurrentState, []);
        }

        private Reply Inserted(HitTarget aim, string text, Option<(int Start, int End)> replaced, Option<int> revision, bool unmark, bool pasted) {
            TextEditorState starting = pasted && CurrentState.IsComposing ? CurrentState.Settle(commit: true, Rules) : CurrentState;
            (TextEditorState next, bool accepted) = starting.Commit(text, replaced, revision, Rules, unmark);
            if (!accepted) return Session(aim, CurrentState, []);
            bool textChanged = !string.Equals(next.Selection.Text, CurrentState.Selection.Text, StringComparison.Ordinal) || CurrentState.IsComposing;
            return Session(aim, next, textChanged ? [Text.Write(EditPhase.Preview, next.Selection.Text)] : []);
        }

        private Reply Assigned(HitTarget aim, string raw) {
            string normalized = TextEditorState.Normalize(raw, Rules);
            Fin<string> checkedValue = ValidateCommit(normalized, None);
            return checkedValue.Match(
                Succ: value => {
                    TextSelection selection = new(value, value.Length, value.Length) { Affinity = CaretAffinity.Trailing };
                    TextEditorState next = CurrentState.Synced(selection);
                    Seq<IO<Unit>> effects = [Text.Write(EditPhase.Commit, value) >> Submitted.Map(submit => submit(value)).IfNone(unitIO)];
                    return Rules.Lines <= 1
                        ? new Reply(effects + Selection.Map(bound => bound.Write(EditPhase.Commit, selection)).ToSeq(), None) { ClearedEntering = true }
                        : Session(aim, next, effects);
                },
                Fail: error => Session(aim, CurrentState, [Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], Some(error)));
        }

        private Reply Deleted(HitTarget aim, TextEditorState state, TextEditCommand.Delete delete, Option<Typeset> typeset) {
            TextEditorState next = state.Delete(delete.Forward, delete.ByWord, delete.ToLineEnd, typeset, Rules);
            bool textChanged = !string.Equals(next.Selection.Text, state.Selection.Text, StringComparison.Ordinal);
            return Session(aim, next, textChanged ? [Text.Write(EditPhase.Preview, next.Selection.Text)] : []);
        }

        private Reply Undone(HitTarget aim, (TextEditorState State, bool Changed) step)
            => !step.Changed
                ? Session(aim, step.State, [])
                : Session(aim, step.State, [Text.Write(EditPhase.Preview, step.State.Selection.Text)]);

        private Reply Suggested(HitTarget aim, TextEditorState state, string suggestion) {
            (TextEditorState next, bool accepted) = state.ApplySuggestion(suggestion, Rules);
            return accepted ? Session(aim, next, [Text.Write(EditPhase.Preview, next.Selection.Text)]) : Session(aim, state, []);
        }

        private Reply SettledReply(HitTarget aim, TextEditorState state, bool commit) {
            if (!state.IsComposing) return Session(aim, state, []);
            TextEditorState next = state.Settle(commit, Rules);
            Seq<IO<Unit>> effects = commit && !string.Equals(next.Selection.Text, state.BaselineText, StringComparison.Ordinal)
                ? [Text.Write(EditPhase.Preview, next.Selection.Text)]
                : [];
            return Session(aim, next, effects);
        }

        private Reply Copied(HitTarget aim, bool cut) {
            TextEditorState state = CurrentState;
            if (Rules.Secret || !state.Selection.HasSelection) return Session(aim, state, []);
            string copied = state.Selection.Selected;
            TextEditorState next = cut ? state.Delete(forward: false, byWord: false, toLineEnd: false, DraftedFor(aim, state.Selection), Rules) : state;
            Seq<IO<Unit>> effects = cut && !string.Equals(next.Selection.Text, state.Selection.Text, StringComparison.Ordinal)
                ? [Text.Write(EditPhase.Preview, next.Selection.Text)]
                : [];
            return Session(aim, next, effects, lifted: Some(IO.pure<Transfer>(new Transfer.Text(copied))));
        }

        private Reply Confirmed(HitTarget aim) {
            if (Rules.Lines > 1) return Inserted(aim, "\n", None, None, unmark: false, pasted: false);
            TextEditorState settled = CurrentState.Settle(commit: true, Rules);
            string text = settled.Selection.Text;
            return ValidateCommit(text, settled.PendingConfirmation).Match(
                Succ: value => new Reply([
                    Text.Write(EditPhase.Commit, value) >> Submitted.Map(submit => submit(value)).IfNone(unitIO),
                ], None) { ClearedEntering = true },
                Fail: error => {
                    TextEditorState held = settled with { PendingConfirmation = Some(text), Revision = settled.Revision + 1 };
                    return Session(aim, held, [Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], Some(error));
                });
        }

        private Reply CancelledEdit(HitTarget aim) {
            TextEditorState state = CurrentState;
            if (state.IsComposing) return Session(aim, state.CancelComposition(), []);
            Seq<IO<Unit>> effects = PreserveOnBlur ? [Text.Write(EditPhase.Cancel, state.BaselineText)] : [];
            return new Reply(effects, None) { ClearedEntering = true };
        }

        private Fin<string> ValidateCommit(string text, Option<string> pendingConfirmation)
            => !TextEditorState.FitsLength(text, Rules)
                ? Fault.Of(UIReason.Range, text)
                : Text.Domain.Admitted(text).Bind(admitted =>
                    Confirm.Match(Some: check => check(admitted, pendingConfirmation), None: () => FinSucc(admitted)));

        private TextEditorState CurrentState
            => Editor.Map(held => held.IsComposing ? held : Text.Value.Filter(value => !string.Equals(value, held.Selection.Text, StringComparison.Ordinal))
                    .Map(value => held.Synced(new TextSelection(value, value.Length, value.Length)))
                    .IfNone(held))
                .IfNone(() => TextEditorState.From(CurrentSelection, Text.Value.IfNone("")));

        private TextSelection CurrentSelection
            => Selection.Bind(static selection => selection.Value).Filter(selection => Text.Value == Some(selection.Text))
                .IfNone(() => Text.Value.Map(static text => new TextSelection(text, text.Length, text.Length)).IfNone(() => new TextSelection("", 0, 0)));

        private Reply Session(HitTarget aim, TextEditorState state, Seq<IO<Unit>> effects, Option<Error> refused = default, Option<IO<Transfer>> lifted = default) {
            TextSession session = MakeSession(aim, state, refused);
            return new(effects + Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq(),
                Some(new Track(_ => Session(aim, state, [], refused), static _ => [], static () => []) {
                    Cursor = CursorShape.Text,
                    Lifted = lifted,
                    Entering = session,
                }));
        }

        private TextSession MakeSession(HitTarget aim, TextEditorState state, Option<Error> refused) {
            Option<LayoutNode.Text> textNode = aim.Owner.Layout.TextNode;
            Option<Typeset> drafted = textNode.Map(node => Drafted(node, state.Selection));
            TextGeometry geometry = BuildGeometry(aim, textNode, state.Selection, drafted, Rules.Secret);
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

        private static Option<Typeset> DraftedFor(HitTarget aim, TextSelection selection)
            => aim.Owner.Layout.TextNode.Map(node => Drafted(node, selection));

        internal static Typeset Drafted(LayoutNode.Text text, TextSelection selection) {
            if (!selection.HasMarkedText && string.Equals(text.Written.Content, selection.Text, StringComparison.Ordinal))
                return text.Typeset;
            (Passage passage, _) = Typesetting.Composed(
                text.Typeset.Paragraph.Passage.Shaping,
                text.Inner,
                text.Written with { Spans = [selection.Text] },
                Some(selection),
                text.Typeset.Paragraph.Passage.Culture);
            return text.Typeset.Paragraph.Passage == passage ? text.Typeset : new Paragraph(passage).At(text.Typeset.Width);
        }

        private static TextGeometry BuildGeometry(HitTarget aim, Option<LayoutNode.Text> textNode, TextSelection selection, Option<Typeset> drafted, bool secret)
            => (from node in textNode
                from set in drafted
                let origin = aim.Owner.Bounds.Location + node.Origin
                select new TextGeometry {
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
                    CharacterIndexAt = panePoint => {
                        if (secret) return None;
                        TextHit hit = set.HitTest(panePoint - origin);
                        return hit.IsInside && hit.OverOffset >= 0 ? Some(hit.OverOffset) : None;
                    },
                    LineRange = offset => TextEditorState.LineBounds(selection.Text, offset, selection.Affinity, Some(set)),
                    WordRange = offset => TextEditorState.WordBounds(selection.Text, offset, Some(set)),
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

        private static int PageLines(HitTarget aim, Option<Typeset> typeset)
            => typeset.Bind(static set => set.Lines.Head).Map(line => line.Metrics.Height > 0f ? int.Max(1, (int)(aim.Owner.Bounds.Height / line.Metrics.Height)) : 10).IfNone(10);
    }
}
