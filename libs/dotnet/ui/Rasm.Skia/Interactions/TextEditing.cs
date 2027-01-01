using System.Globalization;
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
    private Option<(TextGeometry Text, TextCaret Caret)> Origin { get; } = TextGeometry.Nearest(Texts, Press.From)
        .Map(held => Press.Clicks <= 1 && Press.Convention.ExtendsSelection(Press.Modifiers)
            ? (held.Text, held.Caret with { Offset = Current.WithGraphemeRange(Current.Anchor, Current.Anchor, layout: Some(held.Text.Set)).Anchor })
            : held);

    internal static TextSelection Whole(string content) => new(content, 0, content.Length) { Affinity = CaretAffinity.Trailing };

    internal Option<TextSelection> To(Seq<TextGeometry> visible, SKPoint at) {
        return from origin in Origin
               from held in TextGeometry.Nearest(visible, at)
               select Press.Clicks switch {
                   <= 1 => Current.WithRange(origin.Caret.Offset, held.Caret.Offset, held.Caret.Affinity),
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
                @default: static (held, act) => held.Perform.Convention.TextMoveFor(act, held.Perform.Modifiers).Bind(held.This.Moved),
                copy: static held => held.This.Select.Secret ? Some(new Reply([]))
                    : Some(held.This.Flow.Selected).Filter(static copied => copied.Length > 0).Map(static copied => new Reply([]) { Copied = Some(IO.pure<DataTransfer>(copied)) }),
                selectAll: static held => held.This.Spanning.Stepped(static current => Some(TextPress.Whole(current.Text)))),
            Gesture.Text { Input: InputEvent.TextInput.Move move } => Moved(move),
            Gesture.Text { Input: InputEvent.TextInput.Select selection } when !Select.Secret && selection.Fits(Text.Written.Content)
                => Some(selection.Within(new TextSelection(Text.Written.Content), Some(Text.Typeset)))
                    .Bind(local => Spanning.Stepped(current => Some(current.WithRange(At + local.Anchor, At + local.Focus, local.Affinity)))),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Text => None,
        };

    // --- [MOVES]

    private Option<Reply> Moved(InputEvent.TextInput.Move move) {
        (CaretDirection direction, TextGranularity granularity, bool extend) = move;
        int focus = TextSelection.Clamp(Flow.Text, Flow.Focus);
        Option<TextGeometry> slice = AtOffset(focus, Flow.Affinity);
        Option<TextLayout> layout = slice.Map(static held => held.Set);
        (int low, int high) = slice.Map(static held => (held.Start, held.End)).IfNone(() => TextBoundaries.ParagraphAt(Flow.Text, focus));
        float page = granularity is TextGranularity.Page ? Aim.Owner.Path.Inits.Rev().Choose(Aim.Tree.ScrollerAt)
            .Find(static scroller => scroller.Axis == PhysicalAxis.Vertical).Bind(scroller => Aim.Tree.Visible(scroller.Owner)).IfNone(Aim.Owner.Bounds).Height : 0f;
        bool across = granularity is TextGranularity.Character && !extend && Flow.HasSelection && (Flow.Anchor < low || Flow.Anchor > high);
        int origin = across ? Flow.Range.Start : focus;
        bool forward = direction is CaretDirection.Forward or CaretDirection.Down
            || (direction is CaretDirection.Left or CaretDirection.Right && (direction is CaretDirection.Right) != (origin == focus ? slice : AtOffset(origin, CaretAffinity.Leading))
                .Exists(text => text.Set.DirectionAt(origin - text.Start) is TextDirection.RightToLeft));
        return Spanning.Stepped(current => Some((granularity, direction, low is 0 && high == current.Length) switch {
            (_, _, true) or (TextGranularity.Document or TextGranularity.Paragraph, _, _)
                => new TextEditorState(current).Move(direction, granularity, extend, layout, page).Selection,
            (TextGranularity.Page, _, _) or (TextGranularity.Character, CaretDirection.Up or CaretDirection.Down, _) => Vertical(),
            (TextGranularity.Character, _, _) when across => new TextEditorState(current).Move(forward ? CaretDirection.Forward : CaretDirection.Backward).Selection,
            (TextGranularity.Character or TextGranularity.Word or TextGranularity.Line, _, _) => Local(),
        }));

        Option<TextGeometry> AtOffset(int at, CaretAffinity affinity)
            => Slices.Find(text => text.Start <= at && at <= text.End).Map(text => affinity switch {
                CaretAffinity.Leading when at == text.End => Slices.Find(next => next.Start == at).IfNone(text),
                CaretAffinity.Trailing when at == text.Start => Slices.Find(previous => previous.End == at).IfNone(text),
                _ => text,
            });

        TextSelection Local() {
            TextSelection local = new(layout.Map(static set => set.Text).IfNone(() => Flow.Text[low..high]), int.Clamp(Flow.Anchor, low, high) - low, focus - low) { Affinity = Flow.Affinity };
            TextSelection moved = new TextEditorState(local).Move(direction, granularity, extend, layout).Selection;
            return granularity is not TextGranularity.Line && (granularity is TextGranularity.Word || extend || !Flow.HasSelection) && moved.Focus == local.Focus
                && (moved.Affinity == local.Affinity || direction is CaretDirection.Forward or CaretDirection.Backward)
                ? Crossed() : Reached(low + moved.Focus, moved.Affinity);
        }

        TextSelection Vertical() {
            Option<TextCaret> caret = slice.Map(text => text.CaretAt(focus, Flow.Affinity));
            Option<float> column = Flow.PreferredX || caret.Map(static held => held.Primary.MidX);
            return (from text in slice
                    from held in caret
                    from x in column
                    let line = held.Line + (forward ? 1 : -1)
                    from next in granularity is TextGranularity.Character && line >= 0 && line < text.VisualLines.Count
                        ? text.CaretAt(new SKPoint(x, text.VisualLines[line].Bounds.MidY))
                        : TextGeometry.Nearest(granularity is TextGranularity.Page ? Slices : Slices.Filter(other => other != text && (forward ? other.Start >= high : other.End <= low)),
                            new SKPoint(x, held.Primary.MidY + (forward ? page : -page))).Map(static hit => hit.Caret)
                    where next.Offset != focus || next.Affinity != Flow.Affinity
                    select Reached(next.Offset, next.Affinity)).IfNone(Crossed) with { PreferredX = column };
        }

        TextSelection Crossed() {
            int next = forward ? high + StringInfo.GetNextTextElementLength(Flow.Text.AsSpan(high..)) : low - 1;
            return forward && granularity is not TextGranularity.Word
                ? Reached(next, high == Flow.Length ? CaretAffinity.Trailing : CaretAffinity.Leading)
                : Adjacent(TextBoundaries.ParagraphAt(Flow.Text, next));
        }

        TextSelection Adjacent((int Start, int End) paragraph) {
            int start = forward ? high : paragraph.Start;
            int at = forward ? 0 : low - start;
            TextSelection edge = new(Flow.Text[start..(forward ? paragraph.End : low)], at, at);
            TextSelection moved = new TextEditorState(edge).Move(forward ? CaretDirection.Forward : CaretDirection.Backward,
                granularity is TextGranularity.Word ? TextGranularity.Word : TextGranularity.Character).Selection;
            return Reached(start + moved.Focus, moved.Affinity);
        }

        TextSelection Reached(int offset, CaretAffinity affinity) => Flow.WithRange(extend ? Flow.Anchor : offset, offset, affinity);
    }
}

internal sealed record TextEntry(Interaction.Enter Enter, HitTarget Aim) {
    private Key Field => Aim.Editing.Map(static session => session.Field).IfNone(() => new Key.Path(Aim.Owner.Path));
    private float Height => Aim.Tree.At(Aim.Owner.Path).Map(static placed => placed.Frame.Height).IfNone(Aim.Owner.Bounds.Height);

    private TextEditorState State
        => Enter.Limited(Aim.Editing.Bind(static session => session.Editor).IfNone(() => new TextEditorState(
            (Enter.CurrentSelection || Enter.Text.Value.Map(static text => new TextSelection(text))).IfNone(static () => new TextSelection("")))));

    // --- [ANSWERS]

    internal bool CanPerform(InputAction act)
        => act == InputAction.Copy ? !Enter.Rules.Secret
            : act == InputAction.Cut ? Enter.Text.Settable && !Enter.Rules.Secret
            : act == InputAction.SelectAll ? Enter.Text.Settable || !Enter.Rules.Secret
            : Enter.Text.Settable && (act.Activates || act == InputAction.Cancel || act == InputAction.Delete || act == InputAction.Paste);

    internal Option<Reply> Began(Gesture.Press press)
        => from current in Some(State)
           where Enter.Text.Settable || !Enter.Rules.Secret
           let state = current.FinishComposition()
           let geometry = Geometry(state.Selection)
           let pressed = new TextPress(press, geometry.ToSeq(), state.Selection)
           from picked in Aim.Owner.Layout.TextNode.IsNone ? Some(state) : pressed.To(pressed.Texts, press.From).Map(state.Select)
           select Session(picked, Previewed(Enter, current, picked).ToSeq(), selecting: Some(pressed), geometry: geometry);

    internal Option<Reply> Performed(Gesture gesture) {
        TextEditorState state = State;
        return !Enter.Text.Settable && Enter.Rules.Secret ? None : gesture switch {
            Gesture.Text text => Commanded(state, text.Input),
            Gesture.Perform perform when perform.Action.Toward.IsSome || CanPerform(perform.Action) => perform.Action.SwitchPartially(
                (This: this, State: state, Perform: perform),
                @default: static (held, act) => held.Perform.Convention.TextMoveFor(act, held.Perform.Modifiers)
                    .Bind(move => held.This.Commanded(held.State, move)),
                press: static held => Some(held.This.Session(held.State, [])),
                confirm: static held => Some(held.This.Confirmed(held.State, held.Perform.Convention.IsCommand(held.Perform.Modifiers))),
                cancel: static held => Some(held.This.Cancelled(held.State)),
                delete: static held => held.This.Commanded(held.State, held.Perform.Convention.DeleteFor(held.Perform.Modifiers, forward: false)),
                copy: static held => held.This.Copied(held.State, cut: false),
                cut: static held => held.This.Copied(held.State, cut: true),
                selectAll: static held => Some(held.This.Preview(held.State, held.State.SelectAll()))),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform => None,
        };
    }

    // --- [COMMANDS]

    private Option<Reply> Commanded(TextEditorState state, InputEvent.TextInput command) {
        return command switch {
            InputEvent.TextInput.Move move => Drafted((draft, laid) => draft.Move(move.Direction, move.By, move.Extend, laid, Height)),
            InputEvent.TextInput.Select selection when !Enter.Rules.Secret && selection.Fits(state.Selection.Text)
                => Drafted((draft, laid) => selection.Fits(draft.Selection.Text) ? draft.Select(selection.Within(draft.Selection, laid)) : draft),
            InputEvent.TextInput.Select => None,
            InputEvent.TextInput when !Enter.Text.Settable => None,
            InputEvent.Inserted inserted => Preview(state, state.Commit(inserted.Text, inserted.Replaced, inserted.Unmark)),
            InputEvent.Composed composed => Session(state.Compose(composed.Marked, composed.Replaced), []),
            InputEvent.TextInput.CancelComposition => state.IsComposing ? Some(Preview(state, state.FinishComposition(commit: false))) : None,
            InputEvent.TextInput.Delete delete => Drafted((draft, laid) => draft.Delete(delete.Direction, delete.By, laid, Height)),
            InputEvent.TextInput.Paste paste => Preview(state, state.FinishComposition().Commit(paste.Text)),
            InputEvent.TextInput.Assign assign => Enter.Rules.Secret ? None : Some(Submitted(state, Some(assign.Text))),
            InputEvent.TextInput.Undo => Preview(state, state.Undo()),
            InputEvent.TextInput.Redo => Preview(state, state.Redo()),
        };

        Reply Drafted(Func<TextEditorState, Option<TextLayout>, TextEditorState> change) {
            TextEditorState draft = state.FinishComposition();
            Option<TextLayout> laid = Aim.Owner.Layout.TextNode.Map(node => TextEntry.Drafted(node, draft.Selection));
            return Preview(state, change(draft, laid), laid: laid);
        }
    }

    private Option<Reply> Copied(TextEditorState state, bool cut)
        => from draft in Some(cut ? state.FinishComposition() : state)
           where draft.Selection.HasSelection
           select Preview(state, cut ? draft.Delete(CaretDirection.Backward) : state) with { Copied = Some(IO.pure<DataTransfer>(draft.Selection.Selected)) };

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
        return Enter.Validate(text, assignment.IsSome ? None : Aim.Editing.Bind(static session => session.Unconfirmed)).Match(
            Succ: value => {
                IO<Unit> write = Enter.Text.Write(EditPhase.Commit, value) >> Enter.Submitted.Map(submit => submit(value)).IfNone(unitIO);
                TextSelection selection = assignment.IsNone && string.Equals(value, state.Selection.Text, StringComparison.Ordinal)
                    ? state.Selection : new(value) { Affinity = CaretAffinity.Trailing };
                return state.Multiline
                    ? Session((assignment.IsSome ? Enter.Limited(new TextEditorState(selection)) : state.Select(selection)) with { SavedText = value, Revision = state.Revision + 1 }, [write])
                    : new Reply(Seq(write) + Enter.Selection.Map(bound => bound.Write(EditPhase.Commit, selection)).ToSeq()) { FinishedEditing = Field };
            },
            Fail: error => Session(assignment.IsSome ? state : state with { Revision = state.Revision + 1 },
                [Enter.Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], refused: Some(error), unconfirmed: assignment.IsSome ? None : Some(text)));
    }

    private Reply Cancelled(TextEditorState state)
        => state.IsComposing ? Preview(state, state.FinishComposition(commit: false))
            : new Reply((state.IsModified ? Seq(Reverted(Enter, state)) : [])
                + Enter.Closed.Filter(_ => state.SavedText.Length is 0).ToSeq()) { FinishedEditing = Field };

    private static IO<Unit> Reverted(Interaction.Enter enter, TextEditorState state)
        => enter.Text.Write(EditPhase.Cancel, state.SavedText) >> enter.Selection.Map(bound => {
            TextSelection prior = state.FinishComposition(commit: false).Selection.Unmarked();
            return bound.Write(EditPhase.Cancel, string.Equals(prior.Text, state.SavedText, StringComparison.Ordinal) ? prior : new TextSelection(state.SavedText));
        }).IfNone(unitIO);

    // --- [SESSIONS]

    private Reply Preview(TextEditorState before, TextEditorState next, Option<TextLayout> laid = default)
        => Session(next, Previewed(Enter, before, next).ToSeq(), geometry: Geometry(next.Selection, laid), tells: Aim.Editing.IsNone || before.Selection != next.Selection);

    private static Option<IO<Unit>> Previewed(Interaction.Enter enter, TextEditorState before, TextEditorState next)
        => enter.Text.Settable && !next.IsComposing && !string.Equals(before.FinishComposition(commit: false).Selection.Text, next.Selection.Text, StringComparison.Ordinal)
            ? Some(enter.Text.Write(EditPhase.Preview, next.Selection.Text)) : None;

    private Option<TextGeometry> Geometry(TextSelection selection, Option<TextLayout> laid = default)
        => Aim.Owner.Layout.TextNode.Bind(node => TextGeometry.Of(Aim.Tree, node,
            laid.Filter(held => !selection.HasMarkedText && string.Equals(held.Text, selection.Text, StringComparison.Ordinal))
                .IfNone(() => Drafted(node, selection))));

    private Reply Session(TextEditorState state, Seq<IO<Unit>> effects, Option<Error> refused = default, Option<string> unconfirmed = default,
        Option<TextPress> selecting = default, Option<TextGeometry> geometry = default, bool tells = true) {
        TextSession session = new(Aim.Tree.Pane, Field, state.Selection, Enter.Rules) {
            Frame = Aim.Owner.Bounds,
            Geometry = geometry || Geometry(state.Selection),
            Revision = state.Revision,
            ReadOnly = !Enter.Text.Settable,
            CanUndo = state.CanUndo,
            CanRedo = state.CanRedo,
            Refused = refused | Enter.Text.Refused,
            Unconfirmed = unconfirmed,
            Editor = Some(state),
            Blurred = Blurred(Enter, state),
        };
        return new(effects + (tells ? Enter.Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq() : []),
            selecting.Map(pressed => new Track {
                Cursor = CursorShape.Text,
                Step = moved => from drag in moved is Gesture.Press press ? Some(press) : None
                                from target in drag.Tree.Filter(tree => !ReferenceEquals(tree, Aim.Tree)).Match(
                                    Some: tree => tree.InteractionAt(Aim.Owner.Path).Map(owner => this with { Aim = Aim with { Tree = tree, Owner = owner } }),
                                    None: () => Some(this))
                                let relocated = !ReferenceEquals(target, this)
                                let visible = relocated ? target.Geometry(state.Selection) : session.Geometry
                                from selection in pressed.To(visible.ToSeq(), drag.Pointer)
                                let changed = selection != state.Selection
                                where changed || relocated
                                select target.Session(state.Select(selection), [], selecting: selecting, geometry: visible, tells: changed),
            })) { Entering = Some(session) };
    }

    private static IO<Unit> Blurred(Interaction.Enter enter, TextEditorState state)
        => (enter.Text.Settable && state.IsModified, enter.PreserveOnBlur, state.IsComposing) switch {
            (true, false, _) => Reverted(enter, state),
            (true, true, true) => IO.lift(() => state.FinishComposition()).Bind(next =>
                Previewed(enter, state, next).IfNone(unitIO)
                    >> enter.Selection.Filter(_ => state.Selection != next.Selection).Map(bound => bound.Write(EditPhase.Preview, next.Selection)).IfNone(unitIO)),
            _ => unitIO,
        };

    private static TextLayout Drafted(LayoutNode.Text text, TextSelection selection)
        => !selection.HasMarkedText && string.Equals(text.Typeset.Text, selection.Text, StringComparison.Ordinal) ? text.Typeset
            : Typesetting.Composed(text.Typeset.Fonts, text.Inner, text.Written with { Spans = [selection.Text], Placeholder = None }, Some(selection), text.Typeset.Culture, text.Typeset.Width).Laid;
}
