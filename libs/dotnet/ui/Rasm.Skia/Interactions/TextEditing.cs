using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TextPress(Gesture.Press Press, Seq<TextGeometry> Texts, TextSelection Current) {
    private Option<(TextGeometry Text, TextCaret Caret)> Origin { get; } = TextGeometry.Nearest(Texts, Press.From);

    internal static TextSelection Whole(string content) => new(content, 0, content.Length) { Affinity = CaretAffinity.Trailing };

    internal Option<TextSelection> To(Seq<TextGeometry> visible, SKPoint at) {
        return from origin in Origin
               from held in TextGeometry.Nearest(visible, at)
               select Press.Clicks switch {
                   <= 1 => Current.WithRange(Press.Convention.ExtendsSelection(Press.Modifiers)
                       ? Current.WithGraphemeRange(Current.Anchor, Current.Anchor, layout: Some(origin.Text.Set)).Anchor : origin.Caret.Offset, held.Caret.Offset, held.Caret.Affinity),
                   2 or 3 => Joined(Bounds(origin.Text, origin.Caret, Press.From), Bounds(held.Text, held.Caret, at)),
                   _ => Whole(Current.Text),
               };

        (int Start, int End) Bounds(TextGeometry text, TextCaret caret, SKPoint point)
            => Press.Clicks is 2 ? text.WordRange(text.CharacterAt(point).IfNone(caret.Offset)) : text.LineRange(caret.Offset, caret.Affinity);

        TextSelection Joined((int Start, int End) first, (int Start, int End) last)
            => last.Start < first.Start
                ? Current.WithRange(first.End, last.Start, CaretAffinity.Leading)
                : Current.WithRange(first.Start, int.Max(first.End, last.End), CaretAffinity.Trailing);
    }
}

internal sealed record FlowSelection(Interaction.Select Select, HitTarget Aim, LayoutNode.Text Text, TextSelection Flow, int At, Seq<TextGeometry> Slices) {
    private Tracking<TextSelection> Spanning => new(Flow, [Tracking<TextSelection>.Observe(identity, Select.Selection.Write)], CursorShape.Text);

    internal static Option<FlowSelection> Of(Interaction.Select chosen, HitTarget aim)
        => aim.Owner.Layout.TextNode.Map(text => {
            string content = text.Written.Content;
            Seq<TextGeometry> own = TextGeometry.Of(aim.Tree, text, text.Typeset).ToSeq();
            return (from flow in chosen.Selection.Value
                    from at in chosen.Located(flow.Text, content)
                    select new FlowSelection(chosen, aim, text, flow, at, chosen.Start.IsNone ? own : chosen.Slices(aim.Tree, flow.Text)))
                    .IfNone(() => new FlowSelection(chosen, aim, text, new TextSelection(content, 0, 0), 0, own));
        });

    // --- [ANSWERS]

    internal Option<Reply> Began(Gesture.Press press) {
        TextPress pressed = new(press, Slices, Flow);
        bool shared = Select.Includes(Text.Written.Content);
        return (Spanning with {
            Step = (_, _, next) => next is Gesture.Press moved ? pressed.To(moved.Tree.Map(Visible).IfNone(Slices), moved.Pointer) : None,
        }).Began(press);

        Seq<TextGeometry> Visible(PaneTree tree)
            => shared ? Select.Slices(tree, Flow.Text)
                : tree.Index.Find(Aim.Owner.Path).Bind(static node => node.TextNode)
                    .Filter(written => string.Equals(written.Written.Content, Flow.Text, StringComparison.Ordinal))
                    .Bind(written => TextGeometry.Of(tree, written, written.Typeset)).ToSeq();
    }

    internal Option<Reply> Performed(Gesture gesture)
        => gesture switch {
            Gesture.Perform perform => perform.Action.SwitchPartially(
                (This: this, Perform: perform),
                @default: static (held, act) => held.Perform.Convention.TextMoveFor(act, held.Perform.Modifiers)
                    .Bind(move => held.This.Moved(move.Direction, move.By, move.Extend)),
                copy: static held => held.This.Select.Secret ? Some(new Reply([], None))
                    : Some(held.This.Flow.Selected).Filter(static copied => copied.Length > 0).Map(static copied => Interaction.Carried(IO.pure<DataTransfer>(copied))),
                selectAll: static held => held.This.Spanning.Stepped(static current => Some(TextPress.Whole(current.Text)))),
            Gesture.EditText { Command: TextEditCommand.Move move } => Moved(move.Direction, move.By, move.Extend),
            Gesture.EditText { Command: TextEditCommand.Select selection } when !Select.Secret
                => Some(selection.Within(new TextSelection(Text.Written.Content), Some(Text.Typeset)))
                    .Bind(local => Spanning.Stepped(current => Some(current.WithRange(At + local.Anchor, At + local.Focus, local.Affinity)))),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Text or Gesture.EditText => None,
        };

    // --- [MOVES]

    private Option<Reply> Moved(CaretDirection direction, TextGranularity by, bool extend) {
        (int start, int end) = Flow.Range;
        int focus = TextSelection.Clamp(Flow.Text, Flow.Focus);
        Option<TextGeometry> slice = Slices.Find(held => focus >= held.Start && focus <= held.End);
        (int low, int high) = slice.Map(static held => (held.Start, held.End)).IfNone(() => TextBoundaries.ParagraphAt(Flow.Text, focus) switch {
            var (start, end) when end > start && Breaks(end - 1) => (start, end - 1),
            var line => line,
        });
        Option<(TextGeometry Text, TextCaret Caret)> caret = slice.Map(held => (held, held.CaretAt(focus, Flow.Affinity)));
        bool sideways = direction is not (CaretDirection.Up or CaretDirection.Down);
        bool forward = direction is CaretDirection.Forward or CaretDirection.Down
            || (direction is CaretDirection.Left or CaretDirection.Right && (direction is CaretDirection.Right) != caret.Exists(static held => held.Caret.IsRtl));
        (int offset, CaretAffinity affinity) = (by, sideways) switch {
            (TextGranularity.Character, true) when !extend && start < end => forward ? (end, CaretAffinity.Trailing) : (start, CaretAffinity.Leading),
            (TextGranularity.Paragraph or TextGranularity.Document, _) => Reached(0, Flow.Length, None),
            (TextGranularity.Page, _) => Facing(Slices, (forward ? 1f : -1f) * Aim.Owner.Path.Inits.Rev().Choose(Aim.Tree.ScrollerAt)
                .Find(static scroller => scroller.Axis == PhysicalAxis.Vertical).Bind(scroller => Aim.Tree.Visible(scroller.Owner)).IfNone(Aim.Owner.Bounds).Height),
            (TextGranularity.Character, false) when !caret.Exists(held => forward ? held.Caret.Line < held.Text.Set.Lines.Count - 1 : held.Caret.Line > 0)
                => Facing(Slices.Filter(held => forward ? held.Start > high : held.End < low), 0f),
            (TextGranularity.Character or TextGranularity.Word, true) when focus == (forward ? high : low) => Crossed(),
            (TextGranularity.Character or TextGranularity.Word or TextGranularity.Line, _) => Reached(low, high, slice.Map(static held => held.Set)),
        };
        return Spanning.Stepped(held => Some(held.WithRange(extend ? held.Anchor : offset, offset, affinity)));

        (int, CaretAffinity) Reached(int from, int to, Option<TextLayout> layout) {
            TextSelection moved = new TextEditorState(new TextSelection(Flow.Text[from..to], focus - from, focus - from) { Affinity = Flow.Affinity })
                .Move(direction, by, extend: true, layout).Selection;
            return (from + moved.Focus, moved.Affinity);
        }

        (int, CaretAffinity) Facing(Seq<TextGeometry> candidates, float distance)
            => (from held in caret
                from next in TextGeometry.Nearest(candidates, new SKPoint(held.Caret.Primary.MidX, held.Caret.Primary.MidY + distance))
                where next.Caret.Offset != focus
                select (next.Caret.Offset, next.Caret.Affinity)).IfNone(Crossed);

        (int, CaretAffinity) Crossed()
            => forward
                ? high < Flow.Length ? (high + (Breaks(high) ? 2 : 1), CaretAffinity.Leading) : (high, CaretAffinity.Trailing)
                : (int.Max(0, low - (low > 1 && Breaks(low - 2) ? 2 : 1)), CaretAffinity.Leading);

        bool Breaks(int offset) => Flow.Text.AsSpan(offset).StartsWith("\r\n", StringComparison.Ordinal);
    }
}

internal sealed record TextEntry(Interaction.Enter Enter, HitTarget Aim) {
    private float Height => Aim.Tree.At(Aim.Owner.Path).Map(static placed => placed.Frame.Height).IfNone(Aim.Owner.Bounds.Height);

    private TextEditorState State
        => Enter.Limited(Enter.Editor.Map(held => held.IsComposing ? held
                : Enter.Text.Value.Filter(value => !string.Equals(value, held.Selection.Text, StringComparison.Ordinal)).Map(value => held.Synced(new TextSelection(value))).IfNone(held))
            .IfNone(() => new TextEditorState(Enter.Selection.Bind(static selection => selection.Value).Filter(selection => Enter.Text.Value == Some(selection.Text))
                .IfNone(() => Enter.Text.Value.Map(static value => new TextSelection(value)).IfNone(static () => new TextSelection(""))))));

    // --- [ANSWERS]

    internal bool CanPerform(InputAction act)
        => act == InputAction.Copy ? !Enter.Rules.Secret
            : act == InputAction.Cut ? Enter.Text.Settable && !Enter.Rules.Secret
            : act == InputAction.SelectAll ? Enter.Text.Settable || !Enter.Rules.Secret
            : Enter.Text.Settable && (act.Activates || act == InputAction.Cancel || act == InputAction.Delete || act == InputAction.Paste);

    internal Option<Reply> Began(Gesture.Press press) {
        TextEditorState current = State;
        TextEditorState state = current.FinishComposition();
        return !Enter.Text.Settable && Enter.Rules.Secret ? None
            : Aim.Owner.Layout.TextNode.Match(Some: node => {
                TextLayout laid = Drafted(node, state.Selection);
                TextPress pressed = new(press, TextGeometry.Of(Aim.Tree, node, laid).ToSeq(), state.Selection);
                return pressed.To(pressed.Texts, press.From).Map(selection => {
                    TextEditorState picked = state.Select(selection);
                    return Session(picked, Previewed(current, picked), selecting: Some<Func<HitTarget, SKPoint, Option<TextSelection>>>((target, point) =>
                        pressed.To(ReferenceEquals(target.Tree, Aim.Tree) ? pressed.Texts : target.Owner.Layout.TextNode
                            .Bind(text => TextGeometry.Of(target.Tree, text, Drafted(text, state.Selection))).ToSeq(), point)), laid: Some(laid));
                });
            }, None: () => Some(Session(state, Previewed(current, state))));
    }

    internal Option<Reply> Performed(Gesture gesture) {
        TextEditorState state = State;
        return !Enter.Text.Settable && Enter.Rules.Secret ? None : gesture switch {
            Gesture.Text { Input: var input } when Enter.Text.Settable && input.Field.ForAll(target => target == new Key.Path(Aim.Owner.Path))
                && input.Revision.ForAll(expected => expected == state.Revision) => input switch {
                    InputEvent.Inserted inserted => Preview(state, state.Commit(inserted.Text, inserted.Replaced, inserted.Unmark)),
                    InputEvent.Composed composed => Session(state.Compose(composed.Marked with {
                        Affinity = composed.Affinity.IfNone(composed.Marked.Affinity),
                        Clauses = composed.Clauses.IsEmpty ? composed.Marked.Clauses : composed.Clauses,
                    }, composed.Replaced), []),
                },
            Gesture.EditText edit => Commanded(state, edit.Command),
            Gesture.Perform perform => perform.Action.SwitchPartially(
                (This: this, State: state, Perform: perform),
                @default: static (held, act) => held.Perform.Convention.TextMoveFor(act, held.Perform.Modifiers)
                    .Bind(move => held.This.Commanded(held.State, new TextEditCommand.Move(move.Direction, move.By, move.Extend))),
                press: static held => held.This.Enter.Text.Settable ? Some(held.This.Session(held.State, [])) : None,
                confirm: static held => held.This.Enter.Text.Settable ? Some(held.This.Confirmed(held.State, held.Perform.Convention.IsCommand(held.Perform.Modifiers))) : None,
                cancel: static held => held.This.Enter.Text.Settable ? Some(held.This.Cancelled(held.State)) : None,
                delete: static held => held.This.Commanded(held.State, held.Perform.Convention.DeleteFor(held.Perform.Modifiers, forward: false)),
                copy: static held => held.This.Copied(held.State, held.State, cut: false),
                cut: static held => held.This.Enter.Text.Settable ? held.This.Copied(held.State, held.State.FinishComposition(), cut: true) : None,
                selectAll: static held => Some(held.This.Preview(held.State, held.State.SelectAll()))),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Text => None,
        };
    }

    // --- [COMMANDS]

    private Option<Reply> Commanded(TextEditorState state, TextEditCommand command) {
        return command switch {
            TextEditCommand.Move move => Drafted((draft, laid) => draft.Move(move.Direction, move.By, move.Extend, laid, Height)),
            TextEditCommand.Select selection when !Enter.Rules.Secret && selection.Fits(state.Selection)
                => Drafted((draft, laid) => selection.Fits(draft.Selection) ? draft.Select(selection.Within(draft.Selection, laid)) : draft),
            TextEditCommand.Select => None,
            TextEditCommand when !Enter.Text.Settable => None,
            TextEditCommand.Delete delete => Drafted((draft, laid) => draft.Delete(delete.Direction, delete.By, laid, Height)),
            TextEditCommand.Paste paste => Preview(state, state.FinishComposition().Commit(paste.Text)),
            TextEditCommand.Assign assign when !Enter.Rules.Secret => Submitted(state, Some(assign.Text)),
            TextEditCommand.Assign => None,
            TextEditCommand.Undo => Preview(state, state.Undo()),
            TextEditCommand.Redo => Preview(state, state.Redo()),
            TextEditCommand.Settle settle => Preview(state, state.FinishComposition(settle.Commit)),
            TextEditCommand.Suggest suggest => Preview(state, state.Commit(suggest.Text, Some((0, state.Selection.Length)))),
        };

        Reply Drafted(Func<TextEditorState, Option<TextLayout>, TextEditorState> change) {
            TextEditorState draft = state.FinishComposition();
            Option<TextLayout> laid = Aim.Owner.Layout.TextNode.Map(node => TextEntry.Drafted(node, draft.Selection));
            return Preview(state, change(draft, laid), laid: laid);
        }
    }

    private Option<Reply> Copied(TextEditorState state, TextEditorState draft, bool cut)
        => Enter.Rules.Secret || !draft.Selection.HasSelection ? None
            : Some(Preview(state, cut ? draft.Delete(CaretDirection.Backward) : state, Some(IO.pure<DataTransfer>(draft.Selection.Selected))));

    private Reply Confirmed(TextEditorState state, bool command) {
        TextEditorState finished = state.FinishComposition();
        return (command, state.IsComposing, state.Multiline) switch {
            (false, true, _) => Preview(state, finished),
            (false, false, true) => Preview(state, finished.Commit("\n")),
            _ => Submitted(finished),
        };
    }

    private Reply Submitted(TextEditorState state, Option<string> assignment = default) {
        string text = assignment.IfNone(state.Selection.Text);
        return Enter.Validate(text, assignment.IsSome ? None : Enter.Unconfirmed).Match(
            Succ: value => {
                IO<Unit> write = Enter.Text.Write(EditPhase.Commit, value) >> Enter.Submitted.Map(submit => submit(value)).IfNone(unitIO);
                TextSelection selection = assignment.IsNone && string.Equals(value, state.Selection.Text, StringComparison.Ordinal)
                    ? state.Selection : new(value) { Affinity = CaretAffinity.Trailing };
                return state.Multiline
                    ? Session((assignment.IsSome ? Enter.Limited(new TextEditorState(selection)) : state.Select(selection)) with { SavedText = value, Revision = state.Revision + 1 }, [write])
                    : new Reply(Seq(write) + Enter.Selection.Map(bound => bound.Write(EditPhase.Commit, selection)).ToSeq(), None) { ClearedEntering = true };
            },
            Fail: error => Session(assignment.IsSome ? state : state with { Revision = state.Revision + 1 },
                [Enter.Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], refused: Some(error), unconfirmed: assignment.IsSome ? None : Some(text)));
    }

    private Reply Cancelled(TextEditorState state)
        => state.IsComposing ? Preview(state, state.FinishComposition(commit: false))
            : new Reply((Enter.PreserveOnBlur && state.IsModified ? Seq(Enter.Text.Write(EditPhase.Cancel, state.SavedText)) : [])
                + Enter.Closed.Filter(_ => state.SavedText.Length is 0).ToSeq(), None) { ClearedEntering = true };

    // --- [SESSIONS]

    private Reply Preview(TextEditorState before, TextEditorState next, Option<IO<DataTransfer>> lifted = default, Option<TextLayout> laid = default)
        => Session(next, Previewed(before, next), lifted: lifted, laid: laid, tells: Enter.Editor.IsNone || before.Selection != next.Selection);

    private Seq<IO<Unit>> Previewed(TextEditorState before, TextEditorState next)
        => Enter.Text.Settable && !next.IsComposing && !string.Equals(before.FinishComposition(commit: false).Selection.Text, next.Selection.Text, StringComparison.Ordinal)
            ? [Enter.Text.Write(EditPhase.Preview, next.Selection.Text)] : [];

    private Reply Session(TextEditorState state, Seq<IO<Unit>> effects, Option<Error> refused = default, Option<string> unconfirmed = default,
        Option<IO<DataTransfer>> lifted = default, Option<Func<HitTarget, SKPoint, Option<TextSelection>>> selecting = default,
        Option<TextLayout> laid = default, bool tells = true) {
        TextSession session = new(Aim.Tree.Pane, new Key.Path(Aim.Owner.Path), state.Selection, Enter.Rules) {
            Frame = Aim.Owner.Bounds,
            Geometry = Aim.Owner.Layout.TextNode.Bind(node => TextGeometry.Of(Aim.Tree, node,
                laid.Filter(held => !state.Selection.HasMarkedText && string.Equals(held.Text, state.Selection.Text, StringComparison.Ordinal))
                    .IfNone(() => Drafted(node, state.Selection)))),
            Revision = state.Revision,
            ReadOnly = !Enter.Text.Settable,
            CanUndo = state.CanUndo,
            CanRedo = state.CanRedo,
            Refused = refused | Enter.Text.Refused,
            Unconfirmed = unconfirmed,
            Editor = Some(state),
            Cancelled = Enter.Text.Settable && state.IsModified && !Enter.PreserveOnBlur ? Enter.Text.Write(EditPhase.Cancel, state.SavedText) : unitIO,
            PreserveOnBlur = Enter.PreserveOnBlur,
        };
        return new(effects + (tells ? Enter.Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq() : []), Some(Held()));

        Track Held() => new(Moved, static _ => [], static () => []) { Cursor = CursorShape.Text, Lifted = lifted.Map(static transfer => (Keys: Seq<Key>(), Transfer: transfer)), Entering = Some(session) };

        Reply Moved(Gesture moved)
            => (from drag in moved is Gesture.Press press ? Some(press) : None
                from pick in selecting
                from target in drag.Tree.Match(
                    Some: tree => tree.InteractionAt(Aim.Owner.Path).Map(owner => Aim with { Tree = tree, Owner = owner }),
                    None: () => Some(Aim))
                from selection in pick(target, drag.Pointer)
                let changed = selection != state.Selection
                let relocated = !ReferenceEquals(target.Tree, Aim.Tree)
                where changed || relocated
                select (this with { Aim = target }).Session(state.Select(selection), [], refused, unconfirmed, selecting: selecting, laid: relocated ? None : laid, tells: changed))
                .IfNone(() => new Reply([], Some(Held())));
    }

    private static TextLayout Drafted(LayoutNode.Text text, TextSelection selection)
        => !selection.HasMarkedText && string.Equals(text.Typeset.Text, selection.Text, StringComparison.Ordinal) ? text.Typeset
            : Typesetting.Composed(text.Typeset.Fonts, text.Inner, text.Written with { Spans = [selection.Text], Placeholder = None }, Some(selection), text.Typeset.Culture, text.Typeset.Width).Laid;
}
