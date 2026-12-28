using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Parts;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Part {
    public sealed record Chord(Bound<Shortcut> Value) : Part {
        internal Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded) => Recording(recorded.Map(held => held + stroke).IfNone(stroke));

        private (Shortcut.Pressed Chord, Reply Reply) Recording(Shortcut.Pressed chord)
            => (chord, new Reply([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(chord).Reply, _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped))));
    }

    private sealed record TextLeaf(Typeset Set, SKPoint Origin, NodePlace Place, int Start) {
        internal static Option<TextLeaf> Of(PaneTree tree, LayoutNode.Text node, Typeset set, int start = 0)
            => tree.At(node.Path).Map(placed => new TextLeaf(set, placed.Frame.Location + node.Origin, placed.Place, start));

        internal int End => Start + Set.Source.Text.Length;

        internal static Option<(TextLeaf Leaf, TextHit Hit)> Nearest(Seq<TextLeaf> leaves, SKPoint at) {
            return toSeq(leaves.OrderBy(Distance)).Choose(leaf => leaf.Hit(at).Map(hit => (leaf, hit))).Head;

            (float Down, float Across) Distance(TextLeaf leaf) {
                SKRect frame = leaf.ToPane(SKRect.Create(leaf.Set.Size));
                return (Past(frame.Top, frame.Bottom, at.Y), Past(frame.Left, frame.Right, at.X));
            }

            static float Past(float low, float high, float at) => float.Max(0f, float.Max(low - at, at - high));
        }

        internal Option<TextHit> Hit(SKPoint panePoint) => Place.Local(panePoint).Map(point => point - Origin).Filter(InputCoordinates.IsFinite).Map(Set.HitTest);

        internal SKRect ToPane(SKRect local) => Place.Transform.MapRect(NodePlace.Absolute(local, Origin));

        internal SKPoint ToPane(SKPoint local) => Place.Transform.MapPoint(local + Origin);
    }

    public sealed record Select(Bound<TextSelection> Selection) : Part {
        public bool Secret { get; init; }
        public Option<int> Start { get; init; }

        internal Option<TextSelection> Share(string content)
            => from flow in Selection.Value
               from at in Located(flow.Text, content)
               let end = at + content.Length
               let range = flow.Range
               where range.Start == range.End
                   ? range.Start >= at && range.Start <= end
                   : at < end && range.Start < end && range.End > at
               select new TextSelection(content, int.Clamp(flow.Anchor - at, 0, content.Length), int.Clamp(flow.Focus - at, 0, content.Length)) { Affinity = flow.Affinity };

        internal Option<Reply> Spanned(Gesture.Press press, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => {
                (TextSelection current, _, Seq<TextLeaf> leaves) = Flowing(text, aim.Tree);
                bool shared = Start.IsSome && Located(current.Text, text.Written.Content).IsSome;
                Func<Seq<TextLeaf>, SKPoint, Option<TextSelection>> select = Selecting(press, leaves, current);
                return (Spanning(current) with {
                    Step = (_, _, next) => next is Gesture.Press moved
                        ? select(moved.Tree.Map(Visible).IfNone(leaves), moved.Pointer)
                        : None,
                }).Began(press);

                Seq<TextLeaf> Visible(PaneTree tree) => shared ? Siblings(tree, current.Text)
                    : tree.Index.Find(aim.Owner.Path).Bind(static node => node.TextNode)
                        .Filter(written => string.Equals(written.Written.Content, current.Text, StringComparison.Ordinal))
                        .Bind(written => TextLeaf.Of(tree, written, written.Typeset)).ToSeq();
            });

        internal bool CanPerform(Act act) => act == Act.SelectAll || (act == Act.Copy && !Secret);

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => {
                (TextSelection flow, int at, Seq<TextLeaf> leaves) = Flowing(text, aim.Tree);
                return gesture switch {
                    Gesture.Perform perform => perform.Act.SwitchPartially(
                        (Select: this, Flow: flow, Leaves: leaves, Aim: aim, Gesture: perform),
                        @default: static (held, act) => held.Gesture.Convention.TextMoveFor(act, held.Gesture.Modifiers)
                            .Bind(move => held.Select.Moved(held.Aim, held.Flow, held.Leaves, move.Direction, move.Extend)),
                        copy: static held => held.Select.Secret ? Some(new Reply([], None))
                            : Some(held.Flow.Selected).Filter(static copied => copied.Length > 0)
                                .Map(static copied => Carried(IO.pure<Transfer>(new Transfer.Text(copied)), CursorShape.Text)),
                        selectAll: static held => held.Select.Spanning(held.Flow).Stepped(static current => Some(WholeSelection(current.Text)))),
                    Gesture.EditText { Command: TextEditCommand.Move move } => Moved(aim, flow, leaves, move.Direction, move.Extend),
                    Gesture.EditText { Command: TextEditCommand.Selection selection } when !Secret && selection.Matches(0)
                        => Some(selection.Within(new TextSelection(text.Written.Content), Some(text.Typeset)))
                            .Bind(local => Spanning(flow).Stepped(current => Some(current.WithRange(at + local.Anchor, at + local.Focus, local.Affinity)))),
                    Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Text or Gesture.EditText => None,
                };
            });

        private Option<Reply> Moved(HitTarget aim, TextSelection current, Seq<TextLeaf> leaves, TextMove move, bool extend) {
            (int start, int end) = current.Range;
            int focus = TextSelection.ClampUtf16(current.Text, current.Focus);
            Option<TextLeaf> leaf = leaves.Find(held => focus >= held.Start && focus <= held.End);
            (int low, int high) = leaf.Map(static held => (held.Start, held.End)).IfNone(() => TextEditorState.LineBounds(current.Text, focus, current.Affinity, None));
            Option<(TextLeaf Leaf, CaretGeometry Caret)> caret = leaf.Map(held => (held, held.Set.CaretAt(focus - low, current.Affinity)));
            bool forward = move is TextMove.Down or TextMove.PageDown
                || (move is not (TextMove.Up or TextMove.PageUp) && (move is TextMove.Right or TextMove.WordRight) != caret.Exists(static held => held.Caret.IsRtl));
            (int offset, CaretAffinity affinity) = move switch {
                TextMove.Left or TextMove.Right when !extend && start < end => (forward ? end : start, CaretAffinity.Leading),
                TextMove.DocumentStart => (0, CaretAffinity.Leading),
                TextMove.DocumentEnd => (current.Length, CaretAffinity.Trailing),
                TextMove.LineLeft or TextMove.LineRight or TextMove.LineStart or TextMove.LineEnd => Within(),
                TextMove.Up or TextMove.Down when caret.Exists(held => forward ? held.Caret.Line < held.Leaf.Set.Lines.Count - 1 : held.Caret.Line > 0) => Within(),
                TextMove.Up or TextMove.Down => Facing(leaves.Filter(held => forward ? held.Start > high : held.End < low), 0f),
                TextMove.PageUp or TextMove.PageDown => Facing(leaves, (forward ? 1f : -1f) * aim.Owner.Path.Inits.Rev().Choose(aim.Tree.ScrollerAt)
                    .Find(static scroller => scroller.Axis == PhysicalAxis.Vertical).Bind(scroller => aim.Tree.Visible(scroller.Owner)).IfNone(aim.Owner.Bounds).Height),
                TextMove.Left or TextMove.Right or TextMove.WordLeft or TextMove.WordRight => focus == (forward ? high : low) ? Crossed() : Within(),
            };
            return Spanning(current).Stepped(held => Some(held.WithRange(extend ? held.Anchor : offset, offset, affinity)));

            (int, CaretAffinity) Within() {
                TextSelection moved = new TextEditorState(new TextSelection(current.Text[low..high], focus - low, focus - low) { Affinity = current.Affinity })
                    .Move(move, extend: true, leaf.Map(static held => held.Set), 0f).Selection;
                return (low + moved.Focus, moved.Affinity);
            }

            (int, CaretAffinity) Facing(Seq<TextLeaf> candidates, float distance)
                => (from held in caret
                    let at = held.Leaf.ToPane(new SKPoint(held.Caret.Primary.Left, held.Caret.Primary.MidY)) + new SKPoint(0f, distance)
                    from next in TextLeaf.Nearest(candidates, at)
                    let offset = next.Leaf.Start + next.Hit.Offset
                    where offset != focus
                    select (offset, next.Hit.Affinity)).IfNone(Crossed);

            (int, CaretAffinity) Crossed() => forward
                ? high < current.Length ? (high + 1, CaretAffinity.Leading) : (high, CaretAffinity.Trailing)
                : (int.Max(0, low - 1), CaretAffinity.Leading);
        }

        private Option<int> Located(string flow, string content)
            => Start.Match(
                Some: at => at >= 0 && at <= flow.Length && flow.AsSpan(at).StartsWith(content, StringComparison.Ordinal) ? Some(at) : None,
                None: () => string.Equals(flow, content, StringComparison.Ordinal) ? Some(0) : None);

        private (TextSelection Flow, int At, Seq<TextLeaf> Leaves) Flowing(LayoutNode.Text text, PaneTree tree) {
            string content = text.Written.Content;
            Seq<TextLeaf> own = TextLeaf.Of(tree, text, text.Typeset).ToSeq();
            return (from flow in Selection.Value
                    from at in Located(flow.Text, content)
                    select (flow, at, Start.IsNone ? own : Siblings(tree, flow.Text))).IfNone(() => (new TextSelection(content, 0, 0), 0, own));
        }

        internal bool Includes(string content)
            => Start.IsSome && Selection.Value.Exists(flow => Located(flow.Text, content).IsSome);

        internal bool HasVisibleSlice(PaneTree tree)
            => Selection.Value.Exists(flow => Siblings(tree, flow.Text).Head.IsSome);

        private Seq<TextLeaf> Siblings(PaneTree tree, string flow)
            => tree.Watching.Choose(node =>
                from part in node.View.Behavior.Part
                from sibling in part is Select { Start.IsSome: true } held && held.Selection.Key == Selection.Key ? Some(held) : None
                where sibling.Selection.Value.Exists(current => string.Equals(current.Text, flow, StringComparison.Ordinal))
                    && !node.Style.Phase.Has(StyleState.Disabled) && tree.Visible(node.Path).IsSome
                from written in node.TextNode
                from at in sibling.Located(flow, written.Written.Content)
                from leaf in TextLeaf.Of(tree, written, written.Typeset, at)
                select leaf);

        private Tracking<TextSelection> Spanning(TextSelection current)
            => new(current, [Tracking<TextSelection>.Observe(identity, Selection.Write)], CursorShape.Text);
    }

    public sealed record Enter(Bound<string> Text, TextRules Rules) : Part {
        public Option<Bound<TextSelection>> Selection { get; init; }
        public Option<Func<string, IO<Unit>>> Submitted { get; init; }
        public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
        public bool PreserveOnBlur { get; init; }
        internal Option<TextEditorState> Editor { get; init; }

        public Fin<string> Validate(string text, Option<string> pending = default) {
            string draft = TextEditorState.Normalize(text, Rules);
            return TextEditorState.FitsLength(draft, Rules)
                ? Text.Domain.Admitted(draft).Bind(admitted => Confirm.Map(check => check(admitted, pending.Map(prior => TextEditorState.Normalize(prior, Rules)))).IfNone(admitted))
                : Fault.Of(SkiaReason.Range, draft);
        }

        // --- [GESTURES]

        internal bool CanPerform(Act act)
            => act == Act.Copy ? !Rules.Secret
                : act == Act.Cut ? Text.Settable && !Rules.Secret
                : act == Act.SelectAll ? Text.Settable || !Rules.Secret
                : Text.Settable && (act.Activates || act == Act.Cancel || act == Act.Delete || act == Act.Paste);

        internal Option<Reply> Pressed(Gesture.Press press, HitTarget aim) {
            TextEditorState current = CurrentState;
            TextEditorState state = current.Settle(commit: true, Rules);
            return !Text.Settable && Rules.Secret ? None
                : aim.Owner.Layout.TextNode.Match(Some: node => {
                    Typeset set = Drafted(node, state.Selection);
                    Seq<TextLeaf> leaves = TextLeaf.Of(aim.Tree, node, set).ToSeq();
                    Func<Seq<TextLeaf>, SKPoint, Option<TextSelection>> select = Selecting(press, leaves, state.Selection);
                    return select(leaves, press.From).Map(selection => {
                        TextEditorState picked = state.Navigated(selection);
                        return Session(aim, picked, Previewed(current, picked), selecting: Some<Func<HitTarget, SKPoint, Option<TextSelection>>>((target, point) =>
                            select(ReferenceEquals(target.Tree, aim.Tree) ? leaves : target.Owner.Layout.TextNode
                                .Bind(text => TextLeaf.Of(target.Tree, text, Drafted(text, state.Selection))).ToSeq(), point)), laid: Some(set));
                    });
                }, None: () => Some(Session(aim, state, Previewed(current, state))));
        }

        internal Option<Reply> Edited(Gesture gesture, HitTarget aim) {
            TextEditorState state = CurrentState;
            return !Text.Settable && Rules.Secret ? None : gesture switch {
                Gesture.Text { Input: var input } when Text.Settable && input.Field.ForAll(target => target == new Key.Path(aim.Owner.Path))
                    && input.Revision.ForAll(expected => expected == state.Revision) => input switch {
                        InputEvent.Inserted inserted => Preview(aim, state, state.Commit(inserted.Text, inserted.Replaced, None, Rules, inserted.Unmark).State),
                        InputEvent.Composed composed => Session(aim,
                            state.Compose(composed.Marked, composed.Replaced, composed.Clauses, composed.Affinity, None, Rules).State, []),
                    },
                Gesture.EditText edit => Commanded(aim, state, edit.Command),
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Enter: this, Aim: aim, State: state, Gesture: perform),
                    @default: static (held, act) => held.Gesture.Convention.TextMoveFor(act, held.Gesture.Modifiers)
                        .Bind(move => held.Enter.Commanded(held.Aim, held.State, new TextEditCommand.Move(move.Direction, move.Extend))),
                    press: static held => held.Enter.Text.Settable ? Some(held.Enter.Session(held.Aim, held.State, [])) : None,
                    confirm: static held => held.Enter.Text.Settable ? Some(held.Enter.Confirmed(held.Aim, held.State,
                        held.Gesture.Convention.IsCommand(held.Gesture.Modifiers))) : None,
                    cancel: static held => held.Enter.Text.Settable ? Some(held.Enter.CancelledEdit(held.Aim, held.State)) : None,
                    delete: static held => held.Enter.Commanded(held.Aim, held.State, held.Gesture.Convention.DeleteFor(held.Gesture.Modifiers, forward: false)),
                    copy: static held => held.Enter.Copied(held.Aim, held.State, cut: false),
                    cut: static held => held.Enter.Copied(held.Aim, held.State, cut: true),
                    selectAll: static held => Some(held.Enter.Preview(held.Aim, held.State, held.State.SelectAll(held.Enter.Rules)))),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Text => None,
            };
        }

        private Option<Reply> Commanded(HitTarget aim, TextEditorState state, TextEditCommand command) {
            return command switch {
                TextEditCommand.Move move => EditedDraft((draft, set) => draft.Move(move.Direction, move.Extend, set,
                    aim.Tree.At(aim.Owner.Path).Map(static placed => placed.Frame.Height).IfNone(aim.Owner.Bounds.Height))),
                TextEditCommand.Selection selection when !Rules.Secret && selection.Matches(state.Revision)
                    => EditedDraft((draft, set) => string.Equals(draft.Selection.Text, state.Selection.Text, StringComparison.Ordinal)
                        ? draft.Navigated(selection.Within(draft.Selection, set)) : draft),
                TextEditCommand.Selection => None,
                TextEditCommand when !Text.Settable => None,
                TextEditCommand.Delete delete => EditedDraft((draft, set) => draft.Delete(delete.Forward, delete.ByWord, delete.ToLineEnd, set)),
                TextEditCommand.Paste paste => Preview(aim, state, state.Settle(commit: true, Rules).Commit(paste.Text, None, None, Rules).State),
                TextEditCommand.Assign assign when !Rules.Secret => SubmittedText(aim, state, Some(assign.Text)),
                TextEditCommand.Assign => None,
                TextEditCommand.Undo => Preview(aim, state, state.Undo().State),
                TextEditCommand.Redo => Preview(aim, state, state.Redo().State),
                TextEditCommand.Settle settle => Preview(aim, state, state.Settle(settle.Commit, Rules)),
                TextEditCommand.Suggest suggest => Preview(aim, state, state.ApplySuggestion(suggest.Text, Rules).State),
            };

            Reply EditedDraft(Func<TextEditorState, Option<Typeset>, TextEditorState> change) {
                TextEditorState draft = state.Settle(commit: true, Rules);
                Option<Typeset> set = aim.Owner.Layout.TextNode.Map(node => Drafted(node, draft.Selection));
                TextEditorState next = change(draft, set);
                return Preview(aim, state, next, laid: set);
            }
        }

        private Option<Reply> Copied(HitTarget aim, TextEditorState state, bool cut) {
            TextEditorState draft = cut ? state.Settle(commit: true, Rules) : state;
            return Rules.Secret || (cut && !Text.Settable) || !draft.Selection.HasSelection ? None
                : Some(Preview(aim, state, cut ? draft.Delete(forward: false, byWord: false, toLineEnd: false, None) : state,
                    Some(IO.pure<Transfer>(new Transfer.Text(draft.Selection.Selected)))));
        }

        private Reply Confirmed(HitTarget aim, TextEditorState state, bool command) {
            TextEditorState settled = state.Settle(commit: true, Rules);
            return (command, state.IsComposing, Rules.Lines) switch {
                (false, true, _) => Preview(aim, state, settled),
                (false, false, > 1) => Preview(aim, state, settled.Commit("\n", None, None, Rules).State),
                _ => SubmittedText(aim, settled),
            };
        }

        private Reply SubmittedText(HitTarget aim, TextEditorState state, Option<string> assignment = default) {
            string text = assignment.IfNone(state.Selection.Text);
            return Validate(text, assignment.IsSome ? None : state.PendingConfirmation).Match(
                Succ: value => {
                    IO<Unit> write = Text.Write(EditPhase.Commit, value) >> Submitted.Map(submit => submit(value)).IfNone(unitIO);
                    TextSelection selection = assignment.IsNone && string.Equals(value, state.Selection.Text, StringComparison.Ordinal)
                        ? state.Selection : new(value) { Affinity = CaretAffinity.Trailing };
                    return Rules.Lines > 1
                        ? Session(aim, assignment.IsSome ? TextEditorState.From(selection, revision: state.Revision + 1) : state.Navigated(selection) with {
                            BaselineText = value,
                            PendingConfirmation = None,
                            Revision = state.Revision + 1,
                        }, [write])
                        : new Reply(Seq(write) + Selection.Map(bound => bound.Write(EditPhase.Commit, selection)).ToSeq(), None) { ClearedEntering = true };
                },
                Fail: error => Session(aim, assignment.IsSome ? state : state with { PendingConfirmation = Some(text), Revision = state.Revision + 1 },
                    [Text.Edited(new Edit<string>(EditPhase.Preview, _ => error))], Some(error)));
        }

        private Reply CancelledEdit(HitTarget aim, TextEditorState state)
            => state.IsComposing ? Preview(aim, state, state.CancelComposition())
                : new Reply(PreserveOnBlur && state.Dirty ? [Text.Write(EditPhase.Cancel, state.BaselineText)] : [], None) { ClearedEntering = true };

        // --- [SESSIONS]

        private TextEditorState CurrentState
            => Editor.Map(held => held.IsComposing ? held : Text.Value.Filter(value => !string.Equals(value, held.Selection.Text, StringComparison.Ordinal))
                    .Map(value => held.Synced(new TextSelection(value))).IfNone(held))
                .IfNone(() => TextEditorState.From(Selection.Bind(static selection => selection.Value).Filter(selection => Text.Value == Some(selection.Text))
                    .IfNone(() => Text.Value.Map(static text => new TextSelection(text)).IfNone(static () => new TextSelection("")))));

        private Reply Preview(HitTarget aim, TextEditorState before, TextEditorState next, Option<IO<Transfer>> lifted = default, Option<Typeset> laid = default)
            => Session(aim, next, Previewed(before, next), lifted: lifted, laid: laid, notifySelection: Editor.IsNone || before.Selection != next.Selection);

        private Seq<IO<Unit>> Previewed(TextEditorState before, TextEditorState next)
            => Text.Settable && !next.IsComposing && !string.Equals(before.CancelComposition().Selection.Text, next.Selection.Text, StringComparison.Ordinal)
                ? [Text.Write(EditPhase.Preview, next.Selection.Text)] : [];

        private Reply Session(HitTarget aim, TextEditorState state, Seq<IO<Unit>> effects, Option<Error> refused = default,
            Option<IO<Transfer>> lifted = default, Option<Func<HitTarget, SKPoint, Option<TextSelection>>> selecting = default,
            Option<Typeset> laid = default, bool notifySelection = true) {
            TextGeometry geometry = Geometry(aim, state.Selection, laid);
            TextSession session = new(aim.Tree.Pane, new Key.Path(aim.Owner.Path), state.Selection, Rules) {
                Bounds = geometry.FirstVisualLine,
                Geometry = Some(geometry),
                Revision = state.Revision,
                ReadOnly = !Text.Settable,
                CanUndo = state.CanUndo,
                CanRedo = state.CanRedo,
                Refused = refused | Text.Refused,
                Editor = Some(state),
                Cancelled = Text.Settable && state.Dirty && !PreserveOnBlur ? Text.Write(EditPhase.Cancel, state.BaselineText) : unitIO,
                PreserveOnBlur = PreserveOnBlur,
            };
            return new(effects + (notifySelection ? Selection.Map(bound => bound.Write(EditPhase.Preview, state.Selection)).ToSeq() : []), Some(Held()));

            Track Held() => new(Moved, static _ => [], static () => []) { Cursor = CursorShape.Text, Lifted = lifted, Entering = Some(session) };

            Reply Moved(Gesture moved)
                => (moved is Gesture.Press drag
                    ? from pick in selecting
                      from target in drag.Tree.Match(
                          Some: tree => tree.PartAt(aim.Owner.Path).Map(owner => aim with { Tree = tree, Owner = owner }),
                          None: () => Some(aim))
                      from selection in pick(target, drag.Pointer)
                      let changed = selection != state.Selection
                      let relocated = !ReferenceEquals(target.Tree, aim.Tree)
                      where changed || relocated
                      select Session(target, state.Navigated(selection), [], refused, selecting: selecting, laid: relocated ? None : laid, notifySelection: changed)
                    : None)
                    .IfNone(() => new Reply([], Some(Held())));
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

        private TextGeometry Geometry(HitTarget aim, TextSelection selection, Option<Typeset> laid) {
            Option<TextLeaf> leaf = aim.Owner.Layout.TextNode.Bind(node => TextLeaf.Of(aim.Tree, node,
                laid.Filter(held => !selection.HasMarkedText && string.Equals(held.Source.Text, selection.Text, StringComparison.Ordinal)).IfNone(() => Drafted(node, selection))));
            Option<Typeset> set = leaf.Map(static held => held.Set);
            SKRect bounds = aim.Owner.Bounds;
            return new TextGeometry {
                VisualLines = leaf.Map(held => held.Set.Lines.Map(line => {
                    Typeset layout = held.Set;
                    int start = layout.Paragraph.ToSource(line.Start);
                    int end = layout.Paragraph.ToSource(line.ContentEnd(layout.Paragraph.DisplayText));
                    Seq<SKRect> boxes = line.Runs.Map(line.Box);
                    SKRect row = boxes.Head.Map(first => boxes.Tail.Fold(first, SKRect.Union))
                        .IfNone(() => SKRect.Create(layout.CaretAt(start).Primary.Left, line.Y, 0f, line.Metrics.Height));
                    return (Start: start, End: end, Bounds: held.ToPane(row));
                })).IfNone([]),
                SelectionRects = (start, end) => leaf.Map(held => held.Set.SelectionRects(start, end).Map(held.ToPane).Strict()).IfNone([]),
                FirstVisualLine = (start, end) => leaf.Map(held => held.ToPane(held.Set.FirstVisualLineBounds(start, end))).IfNone(bounds),
                CaretAt = (index, affinity) => leaf.Map(held => {
                    CaretGeometry caret = held.Set.CaretAt(index, affinity);
                    return new TextCaret(held.ToPane(caret.Primary), caret.Secondary.Map(held.ToPane), caret.Line, caret.IsRtl,
                        held.ToPane(new SKPoint(caret.Primary.Left, caret.Baseline)).Y);
                }).IfNone(() => new TextCaret(SKRect.Create(bounds.Left, bounds.Top, 0f, bounds.Height), None, 0, IsRtl: false, bounds.Bottom)),
                HitTest = panePoint => Hit(panePoint).Map(static hit => new TextPointHit(hit.Offset, hit.Trailing, hit.Affinity, hit.Line, hit.IsInside))
                    .IfNone(() => new TextPointHit(selection.Focus, selection.Affinity is CaretAffinity.Trailing, selection.Affinity, 0, IsInside: false)),
                CharacterIndexAt = panePoint => Rules.Secret ? None : Hit(panePoint).Filter(static hit => hit.IsInside).Map(static hit => hit.OverOffset),
                LineRange = offset => TextEditorState.LineBounds(selection.Text, offset, offset == selection.Focus ? selection.Affinity : CaretAffinity.Leading, set),
                WordRange = offset => TextEditorState.WordBounds(selection.Text, offset, set),
            };

            Option<TextHit> Hit(SKPoint point) => leaf.Bind(held => held.Hit(point));
        }
    }

    private static Func<Seq<TextLeaf>, SKPoint, Option<TextSelection>> Selecting(Gesture.Press press, Seq<TextLeaf> leaves, TextSelection current) {
        return TextLeaf.Nearest(leaves, press.From).Match(Some: origin => press.Clicks switch {
            <= 1 => ExtendedCaret(origin.Leaf, origin.Hit),
            2 or 3 => ExtendedBounds(Bounds(origin.Leaf, origin.Hit)),
            _ => (_, _) => Some(WholeSelection(current.Text)),
        }, None: static () => static (_, _) => None);

        (int Start, int End) Bounds(TextLeaf leaf, TextHit hit) {
            (int start, int end) = press.Clicks is 2 ? TextEditorState.WordBounds(leaf.Set.Source.Text, hit.IsInside ? hit.OverOffset : hit.Offset, Some(leaf.Set))
                : TextEditorState.LineBounds(leaf.Set.Source.Text, hit.Offset, hit.Affinity, Some(leaf.Set));
            return (leaf.Start + start, leaf.Start + end);
        }

        Func<Seq<TextLeaf>, SKPoint, Option<TextSelection>> ExtendedCaret(TextLeaf leaf, TextHit hit) {
            int anchor = press.Convention.ExtendsSelection(press.Modifiers)
                ? current.WithGraphemeRange(current.Anchor, current.Anchor, typeset: Some(leaf.Set)).Anchor : leaf.Start + hit.Offset;
            return (visible, point) => TextLeaf.Nearest(visible, point).Map(held => current.WithRange(anchor, held.Leaf.Start + held.Hit.Offset, held.Hit.Affinity));
        }

        Func<Seq<TextLeaf>, SKPoint, Option<TextSelection>> ExtendedBounds((int Start, int End) start)
            => (visible, point) => TextLeaf.Nearest(visible, point).Map(held => {
                (int low, int high) = Bounds(held.Leaf, held.Hit);
                return low < start.Start
                    ? current.WithRange(start.End, low, CaretAffinity.Leading)
                    : current.WithRange(start.Start, int.Max(start.End, high), CaretAffinity.Trailing);
            });
    }

    private static TextSelection WholeSelection(string content) => new(content, 0, content.Length) { Affinity = CaretAffinity.Trailing };
}
