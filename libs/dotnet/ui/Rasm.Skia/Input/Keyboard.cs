using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PendingChord<TTarget>(Seq<(TTarget Target, Shortcut.Pressed Next)> Armed, NodaTime.Duration Due) {
    internal Option<PendingChord<TTarget>> Filtered(Func<TTarget, bool> keep)
        => Some(this with { Armed = Armed.Filter(row => keep(row.Target)).Strict() }).Filter(static kept => !kept.Armed.IsEmpty);

    internal static (Option<(TTarget Target, Shortcut Keys)> Fired, Option<PendingChord<TTarget>> Pending) Struck(
        Option<PendingChord<TTarget>> pending, Seq<(TTarget Target, Shortcut Keys)> bindings, Func<Shortcut, bool> struck, NodaTime.Duration now, NodaTime.Duration wait) {
        Seq<(TTarget Target, Shortcut Keys)> continued = pending.Filter(held => now < held.Due).Map(static held => held.Armed).IfNone([])
            .Map(static row => (row.Target, Keys: (Shortcut)row.Next)).Filter(row => struck(row.Keys)).Strict();
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Shortcut.Pressed Next)> armed) =
            Shortcut.Advance(continued.IsEmpty ? bindings : continued);
        return (fired.Head, Some(new PendingChord<TTarget>(armed.Strict(), now + wait)).Filter(next => fired.IsEmpty && !next.Armed.IsEmpty));
    }
}

internal sealed record Keyboard {
    internal static Keyboard Idle { get; } = new();

    internal KeyModifiers Modifiers { get; init; }
    internal Option<Focus> Focus { get; init; }
    internal HashMap<KeyEquivalent, Seq<Key>> Held { get; init; }
    internal Option<PendingChord<Seq<Key>>> Pending { get; init; }
    internal Option<(Seq<Key> Field, Shortcut.Pressed Chord, Track Track)> Recording { get; init; }
    internal Option<TextSession> Entering { get; init; }
    internal Seq<(uint Request, Seq<Key> Path, Option<int> Revision)> Pastes { get; init; }
    internal uint Asked { get; init; }

    internal Option<Seq<Key>> Focused => Focus.Map(static focus => focus.Node);

    internal Option<Key> Pane => Entering.Map(static session => session.Pane) || Focus.Filter(static focus => focus.Traversed).Bind(static focus => focus.Node.Head);

    internal Option<int> Revision(HitMap map, Seq<Key> path)
        => Entering.Filter(session => map.Owner(path).Exists(owner => session.Field == new Key.Path(owner.Path))).Map(static session => session.Revision);

    // --- [TRANSITIONS]

    internal Keyboard Refocused(Option<Focus> next)
        => (next == Focus || next.Exists(held => !held.Traversed && Focused == Some(held.Node))) switch {
            true => this,
            false => this with { Focus = next },
        };

    internal Interaction Editing(InteractionOwner owner)
        => owner.Interaction is Interaction.Enter entry
            ? Entering.Filter(session => session.Field == new Key.Path(owner.Path)).Map<Interaction>(session => entry with {
                Text = entry.Text with { Value = Some(session.Selection.Text) },
                Selection = Some(new Bound<TextSelection>(entry.Text.Key, entry.Text.Name, Some(session.Selection),
                    edit => entry.Selection.Map(selection => selection.Edited(edit)).IfNone(unitIO))),
                Editor = session.Editor,
                Unconfirmed = session.Unconfirmed,
            }).IfNone(owner.Interaction)
            : owner.Interaction;

    internal Option<TextSession> Typing(HitMap map, Openings openings)
        => Entering.Filter(session => !map.Inert(session.Pane) && Focused.Exists(focus => openings.Completing.Exists(completion => completion.Holds(focus))
            || map.Owner(focus).Exists(owner => owner.Interaction is Interaction.Enter && session.Field == new Key.Path(owner.Path))));

    internal (Keyboard Next, Seq<IO<Unit>> Effects) Committed(HitMap map, Openings openings) {
        Keyboard settled = this with { Entering = Typing(map, openings) };
        Keyboard next = settled with { Pastes = Pastes.Filter(held => held.Revision.IsNone || settled.Revision(map, held.Path).IsSome).Strict() };
        return Recording.Filter(recording => !Focused.Exists(focus => focus.StartsWith(recording.Field)))
            .Map(recording => (Next: next with { Recording = None }, Effects: recording.Track.Released(new Gesture.Perform(InputAction.Confirm))))
            .IfNone((Next: next, Effects: Seq<IO<Unit>>()));
    }

    internal Keyboard Pruned(HitMap map, HitMap was) {
        Option<Focus> focus = Focus.Map(held => (from owner in map.Owner(held.Node)
                                                 from lead in owner.Layout.Lead
                                                 where lead != held.Node && map.Speaks(lead)
                                                     && (was.Node(owner.Path).Bind(static layout => layout.Lead) != Some(lead) || !was.Speaks(lead))
                                                 select held with { Node = lead }).IfNone(held))
            .Filter(held => map.Speaks(held.Node)
            && (map.Owner(held.Node).IsSome || map.ScrollerAt(held.Node).IsSome || map.Triggers.Exists(view => view.Anchor == held.Node)
                || map.Node(held.Node).Exists(static layout => layout.View is View.Plotted { Crosshair.IsSome: true })));
        return this with {
            Focus = focus,
            Pending = Pending.Bind(pending => pending.Filtered(map.Speaks)),
            Pastes = Pastes.Filter(held => map.Node(held.Path).IsSome).Strict(),
        };
    }

    // --- [SHORTCUTS]

    internal Option<(Keyboard Next, Seq<IO<Unit>> Effects)> Recorded(HitMap map, InputEvent.Pressed pressed, KeyEquivalent key)
        => from focus in Focused
           from owner in map.Owner(focus)
           from chord in Optional(owner.Interaction as Interaction.Chord)
           let held = Recording.Filter(recording => recording.Field == owner.Path)
           from recorded in (key, pressed.Modifiers, held.IsSome) switch {
               (ConsoleKey.Escape, _, _) => Some((this with { Focus = None, Recording = None }, held.Map(static recording => recording.Track.Cancelled()).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, true) => held.Map(recording => (this with { Recording = None }, recording.Track.Released(new Gesture.Perform(InputAction.Confirm)))),
               (ConsoleKey.Enter, KeyModifiers.None, false) => None,
               (char or ConsoleKey, _, _) when pressed.Repeated => Some((this, Seq<IO<Unit>>())),
               (char or ConsoleKey, _, _) => Some(Struck(owner.Path, chord, held.Map(static recording => recording.Chord), pressed)),
               (null, _, _) => None,
           }
           select recorded;

    private (Keyboard Next, Seq<IO<Unit>> Effects) Struck(Seq<Key> owner, Interaction.Chord chord, Option<Shortcut.Pressed> held, InputEvent.Pressed pressed) {
        (Shortcut.Pressed next, Reply reply) = chord.Struck(new Shortcut.Pressed(pressed.Key) { Modifiers = pressed.Modifiers }, held);
        return (this with { Recording = reply.Track.Map(track => (owner, next, track)) }, reply.Effects);
    }

    internal Seq<(Seq<Key> Target, Shortcut Keys)> Chorded(HitMap map, Key pane) {
        Key first = Focused.Bind(static focus => focus.Head).IfNone(pane);
        return toSeq(map.Panes.Map(static held => held.Tree).Filter(tree => !map.Inert(tree.Pane)).OrderBy(tree => tree.Pane != first))
            .Bind(static tree => tree.Shortcuts)
            .Choose(layout => from shortcut in layout.View.Spoken.Shortcut
                              where Entering.IsNone || !shortcut.Rests
                              from target in layout.Preorder.Find(held => !held.Style.Phase.Has(StyleState.Disabled) && map.Speaks(held.Path))
                              select (Target: target.Path, Keys: shortcut));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeyboardRouting {
    extension(Mount mount) {

        // --- [TRANSFERS]

        internal Option<Mount> Pasting(Seq<Key> path)
            => path.Head.Map(pane => (mount with {
                Keys = mount.Keys with {
                    Pastes = mount.Keys.Pastes.Add((mount.Keys.Asked, path, mount.Keys.Revision(mount.Laid.Map, path))),
                    Asked = mount.Keys.Asked + 1u,
                },
            }).Requested(new HostRequest.Paste(pane, mount.Keys.Asked)).Handled);

        internal Mount Pasted(Key pane, InputEvent.Pasted pasted)
            => mount.Keys.Pastes.Find(held => held.Request == pasted.Request && held.Path.Head == Some(pane)).Map(asked => {
                HitMap map = mount.Laid.Map;
                Seq<(uint Request, Seq<Key> Path, Option<int> Revision)> pending = mount.Keys.Pastes.Filter(held => held.Path != asked.Path || held.Request > asked.Request).Strict();
                Mount answered = mount with { Keys = mount.Keys with { Pastes = pending } };
                return map.Inert(pane) || mount.Keys.Revision(map, asked.Path) != asked.Revision ? answered
                    : answered.Landed(map, asked.Path, pasted.Transfer).Map(landed => landed with {
                        Keys = landed.Keys with {
                            Pastes = landed.Keys.Pastes.Map(later => later.Path == asked.Path && later.Revision == asked.Revision
                                ? later with { Revision = landed.Keys.Revision(map, asked.Path) } : later).Strict(),
                        },
                    }).IfNone(answered);
            }).IfNone(mount);

        private Option<Mount> Landed(HitMap map, Seq<Key> path, DataTransfer transfer)
            => (transfer is DataTransfer.Text text && mount.Keys.Focused.Bind(map.Owner).Map(static owner => owner.Path) == map.Owner(path).Map(static owner => owner.Path)
                    ? mount.Edited(map, path, new Gesture.EditText(new TextEditCommand.Paste(text.Value))) : Option<Mount>.None)
                || Pointers.Accepted(path.Inits.Rev().Choose(prefix => map.Node(prefix).Bind(static layout => layout.Drop)
                       .Map(drop => (prefix, drop, Option<Key>.None, Placement.Inside))), transfer)
                   .Map(target => target.Answer.Match(
                        Succ: effect => (mount with { Pointers = mount.Pointers with { Refusal = None } }).WithEffects([effect]).Handled,
                        Fail: error => mount with { Pointers = mount.Pointers with { Refusal = Some((target.Path, error)) } }));

        // --- [KEYS]

        internal Mount Keyed(Key pane, InputEvent.Pressed pressed, NodaTime.Duration now) {
            HitMap map = mount.Laid.Map;
            ModifierConvention convention = mount.Theme.Host.Modifiers;
            KeyModifiers modifiers = pressed.Modifiers;
            KeyEquivalent key = pressed.CanonicalKey;
            Mount held = mount.Remodified(modifiers);
            Mount resting = held with { Keys = held.Keys with { Pending = None } };
            Option<InputAction> action = InputAction.Of(pressed, Some(convention));
            return (resting.Keys.Recorded(map, pressed, key).Map(recorded => (resting with { Keys = recorded.Next }).WithEffects(recorded.Effects).Handled)
                || resting.Keys.Focused.Bind(focus => map.Owner(focus).Bind(owner => TextKeyed(focus, owner)))
                || (key is ConsoleKey.Escape
                    ? resting.Pointers.Capture.IsSome && resting.Keys.Entering.IsNone ? Some(resting.Cancel().Handled) : Acted()
                    : Triggered() || Acted())
                || key.NumericText(mount.Theme.Host.Format.Culture.NumberFormat)
                    .Bind(text => resting.Numbered(new InputEvent.Inserted(text) { Modifiers = modifiers }, now))).IfNone(resting);

            Option<Mount> Acted() => action.Bind(act => resting.Targeted(pane, new InputEvent.Perform(act, new EventTarget.Focused()) { Modifiers = modifiers }));

            bool Struck(Shortcut keys) => keys.Struck(key, modifiers, convention);

            Option<Mount> Triggered() {
                (Option<(Seq<Key> Target, Shortcut Keys)> fired, Option<PendingChord<Seq<Key>>> pending) = PendingChord<Seq<Key>>.Struck(
                    held.Keys.Pending, resting.Keys.Chorded(map, pane).Filter(row => Struck(row.Keys)), Struck, now, mount.Waits.Chord);
                return fired.Bind(row => row.Keys switch {
                    Shortcut.Pressed => resting.Addressed(map, new Gesture.Perform(InputAction.Press), row.Target),
                    Shortcut.Held when resting.Keys.Held.ContainsKey(key) || pressed.Repeated => Some(resting.Handled),
                    Shortcut.Held => (resting with { Keys = resting.Keys with { Held = resting.Keys.Held.AddOrUpdate(key, row.Target) } })
                        .Addressed(map, new Gesture.Perform(InputAction.Press), row.Target),
                }) || pending.Map(next => (resting with { Keys = resting.Keys with { Pending = Some(next) } }).Handled);
            }

            Option<Mount> TextKeyed(Seq<Key> focus, InteractionOwner owner) {
                bool editing = owner.Interaction is Interaction.Enter && resting.Keys.Entering.Exists(session => session.Field == new Key.Path(owner.Path));
                bool multilineSubmit = editing && owner.Interaction is Interaction.Enter { Text.Settable: true, Rules.Lines: > 1 };
                return (key, modifiers, editing) switch {
                    (ConsoleKey.DownArrow, KeyModifiers.None, _) when owner.Interaction is Interaction.Enter { Rules.Lines: <= 1 } && Listed() is { IsSome: true } listed => listed,
                    (char or ConsoleKey, _, false) when owner.Interaction is not Interaction.Select => None,
                    (ConsoleKey.Backspace, _, true) => Edit(convention.DeleteFor(modifiers, forward: false)),
                    (ConsoleKey.Delete, _, true) => Edit(convention.DeleteFor(modifiers, forward: true)),
                    ('z', KeyModifiers.Primary, true) => Edit(new TextEditCommand.Undo()),
                    ('z', KeyModifiers.Primary | KeyModifiers.Shift, true) or ('y', KeyModifiers.Primary, true) => Edit(new TextEditCommand.Redo()),
                    ('v', KeyModifiers.Primary, true) or (ConsoleKey.Enter, KeyModifiers.None or KeyModifiers.Shift, true) or (ConsoleKey.Escape, _, true) => Acted(),
                    (ConsoleKey.Enter, KeyModifiers.Primary, true) when multilineSubmit => pressed.Repeated ? Some(resting.Handled) : Perform(InputAction.Confirm),
                    ('a' or 'c' or 'x', KeyModifiers.Primary, true) or ('a' or 'c', KeyModifiers.Primary, false) => action.Bind(Perform),
                    (char or ConsoleKey, _, true) when key.IsTextKey(modifiers, convention)
                        => resting.NumericEntry(map).IsSome ? None : Some(resting),
                    (ConsoleKey, _, _) when editing || convention.ExtendsSelection(modifiers) => action.Filter(static act => act.Toward.IsSome).Bind(Perform),
                    (char or ConsoleKey or null, _, _) => None,
                };

                Option<Mount> Listed()
                    => map.Triggers.Find(view => view.Opening.Trigger is Trigger.Press && focus.StartsWith(view.Anchor))
                        .Map(view => resting.Laid.Openings.Open.ContainsKey(view.Anchor) ? resting.Entered(view) : resting.Toggled(map, view, None));
                Option<Mount> Edit(TextEditCommand command) => resting.Performed(map, owner, focus, new Gesture.EditText(command) { Modifiers = modifiers });
                Option<Mount> Perform(InputAction act) => resting.Performed(map, owner, focus, new Gesture.Perform(act) { Modifiers = modifiers });
            }
        }

        internal Mount Unpressed(InputEvent.Released released) {
            Mount held = mount.Remodified(released.Modifiers);
            KeyEquivalent key = released.CanonicalKey;
            return (from node in held.Keys.Held.Find(key)
                    let up = held with { Keys = held.Keys with { Held = held.Keys.Held.Remove(key) } }
                    select up.Addressed(up.Laid.Map, new Gesture.Perform(InputAction.Press), node).IfNone(up)).IfNone(held);
        }

        internal Mount Remodified(KeyModifiers modifiers) {
            Mount held = modifiers == mount.Keys.Modifiers ? mount : (mount with { Keys = mount.Keys with { Modifiers = modifiers } }).Unheld(mount.Laid.Map);
            return held.Pointers.Tracking.Filter(tracking => tracking.Press.Dragged.IsSome && tracking.Press.Modifiers != modifiers)
                .Map(tracking => (tracking with { Press = tracking.Press with { Modifiers = modifiers } }).Tracked(held))
                .Map(moved => moved with { Dispatch = moved.Dispatch with { Taken = held.Dispatch.Taken } }).IfNone(held);
        }

        internal Mount Unheld(HitMap map)
            => mount.Keys.Held.IsEmpty ? mount : toSeq(mount.Keys.Held.Values).Fold(mount with { Keys = mount.Keys with { Held = [] } },
                (held, node) => held.Addressed(map, new Gesture.Perform(InputAction.Press), node).IfNone(held));

        private Option<TextSession> NumericEntry(HitMap map)
            => mount.Keys.Entering.Filter(session => !session.IsComposing && mount.Laid.Openings.Layers(map).Exists(view =>
                view.Opening.Trigger is Trigger.Typed && view.Pane == session.Pane));

        internal Option<Mount> Numbered(InputEvent.Inserted input, NodaTime.Duration now) {
            HitMap map = mount.Laid.Map;
            return (input.Modifiers is KeyModifiers.None or KeyModifiers.Shift && KeyEquivalent.StartsNumber(input.Text, mount.Theme.Host.Format.Culture.NumberFormat)) switch {
                false => None,
                true when mount.Keys.Entering.IsSome => mount.NumericEntry(map).Map(_ => mount.Typed(input)),
                true => from opening in Openings.Numbered(map, mount.Keys.Focused, mount.Pointers.Hover.Head)
                        from next in (mount.Laid.Openings.Open.ContainsKey(opening.Anchor) ? mount : mount.Toggled(map, opening, None)).Arranged(now).ToOption()
                        let opened = next.Laid.Map
                        from tree in next.Laid.Trees.Find(opening.Pane)
                        from found in tree.Layout.Preorder.Choose(node => opened.EnabledInteractionAt(node.Path))
                            .Choose(static owner => owner.Interaction is Interaction.Enter entry ? Some((Owner: owner, Entry: entry)) : None).Head
                        let range = (Start: 0, End: found.Entry.Text.Value.Map(static value => value.Length).IfNone(0))
                        from typed in next.Refocused(Some(found.Owner.Path))
                            .Performed(opened, found.Owner, found.Owner.Path, new Gesture.Text(input with { Replaced = Some(range) }))
                        select typed,
            };
        }

        internal Option<Mount> Edited(HitMap map, Seq<Key> focus, Gesture gesture)
            => map.Owner(focus).Filter(static owner => owner.Interaction is Interaction.Select or Interaction.Enter).Bind(owner => mount.Performed(map, owner, focus, gesture));

        internal Mount Typed(InputEvent.TextInput input) {
            HitMap map = mount.Laid.Map;
            Mount held = mount.Keys.Entering.Filter(_ => mount.Laid.Openings.Completing.Exists(completion => mount.Keys.Focused.Exists(completion.Holds)))
                .Bind(session => mount.Laid.Resolved(session.Field)).Map(field => mount.Refocused(Some(field))).IfNone(mount);
            return held.Keys.Focused.Bind(focus => held.Edited(map, focus, new Gesture.Text(input))).IfNone(mount);
        }
    }
}
