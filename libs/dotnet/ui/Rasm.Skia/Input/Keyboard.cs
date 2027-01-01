using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Keyboard {
    internal static Keyboard Idle { get; } = new();

    internal KeyModifiers Modifiers { get; init; }
    internal Option<Focus> Focus { get; init; }
    internal HashMap<KeyEquivalent, (Seq<Key> Target, Option<Func<bool, IO<Unit>>> Hold)> Held { get; init; }
    internal Option<PendingChord<Seq<Key>>> Pending { get; init; }
    internal Option<(Seq<Key> Field, Shortcut.Pressed Chord, Interaction.Chord Binding)> Recording { get; init; }
    internal Option<TextSession> Entering { get; init; }
    internal Seq<(uint Request, Seq<Key> Path, Option<int> Revision)> Pastes { get; init; }
    internal uint Asked { get; init; }

    internal Option<Seq<Key>> Focused => Focus.Map(static focus => focus.Node);
    internal Option<Key> Pane => Entering.Map(static session => session.Pane) || Focus.Filter(static focus => focus.Traversed).Bind(static focus => focus.Node.Head);

    internal Option<TextSession> Editing(Seq<Key> owner)
        => Entering.Filter(session => session.Field is Key.Path field && field.Matched(owner) == Some(field.Segments.Count));

    internal Option<int> Revision(HitMap map, Seq<Key> path)
        => map.Owner(path).Bind(owner => Editing(owner.Path)).Map(static session => session.Revision);

    // --- [TRANSITIONS]

    internal Keyboard Refocused(Option<Focus> next)
        => (next == Focus || next.Exists(held => !held.Traversed && Focused == Some(held.Node))) switch {
            true => this,
            false => this with { Focus = next },
        };

    internal Option<TextSession> Typing(HitMap map, Openings openings)
        => Entering.Filter(session => !map.Inert(session.Pane) && Focused.Exists(focus => openings.Completing.Exists(completion => completion.Holds(focus))
            || map.Owner(focus).Exists(owner => owner.Interaction is Interaction.Enter && Editing(owner.Path).IsSome)));

    internal (Keyboard Next, Seq<IO<Unit>> Effects) Committed(HitMap map, Openings openings) {
        Keyboard settled = this with { Entering = Typing(map, openings) };
        Keyboard next = settled with { Pastes = Pastes.Filter(held => held.Revision.IsNone || settled.Revision(map, held.Path) == held.Revision).Strict() };
        return Recording.Filter(recording => !Focused.Exists(focus => focus.StartsWith(recording.Field))).Map(next.Finished)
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
           from recorded in (key, pressed.Modifiers) switch {
               (ConsoleKey.Escape, _) => Some((this with { Focus = None, Recording = None }, held.Map(static recording => recording.Binding.Dropped).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None) => held.Map(Finished),
               (char or ConsoleKey, _) when pressed.Repeated => Some((this, Seq<IO<Unit>>())),
               (char or ConsoleKey, _) => Some(Struck(owner.Path, chord, held.Map(static recording => recording.Chord), pressed)),
               (null, _) => None,
           }
           select recorded;

    internal Seq<(Seq<Key> Target, Shortcut Keys)> Chorded(HitMap map, Key pane, Func<Shortcut, bool> struck) {
        Key first = Focused.Bind(static focus => focus.Head).IfNone(pane);
        return toSeq(map.Panes.Map(static held => held.Tree).Filter(tree => !map.Inert(tree.Pane)).OrderBy(tree => tree.Pane != first))
            .Bind(static tree => tree.Shortcuts)
            .Choose(layout => from shortcut in layout.View.Accessibility.Shortcut
                              where struck(shortcut)
                              from target in layout.Preorder.Find(held => !held.Style.Phase.Has(StyleState.Disabled) && map.Speaks(held.Path))
                              select (Target: target.Path, Keys: shortcut));
    }

    private (Keyboard Next, Seq<IO<Unit>> Effects) Struck(Seq<Key> owner, Interaction.Chord chord, Option<Shortcut.Pressed> held, InputEvent.Pressed pressed) {
        Shortcut.Pressed stroke = new(pressed.Key) { Modifiers = pressed.Modifiers };
        Shortcut.Pressed next = held.Map(previous => previous + stroke).IfNone(stroke);
        return (this with { Recording = Some((owner, next, chord)) }, [chord.Value.Write(EditPhase.Step, next)]);
    }

    private (Keyboard Next, Seq<IO<Unit>> Effects) Finished((Seq<Key> Field, Shortcut.Pressed Chord, Interaction.Chord Binding) recording)
        => (this with { Recording = None }, [recording.Binding.Value.Write(EditPhase.Commit, recording.Chord)]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeyboardRouting {
    extension(Mount mount) {

        // --- [TRANSFERS]

        internal Option<Mount> Pasting(Seq<Key> path)
            => path.IsEmpty ? None : Some((mount with {
                Keys = mount.Keys with {
                    Pastes = mount.Keys.Pastes.Add((mount.Keys.Asked, path, mount.Keys.Revision(mount.Laid.Map, path))),
                    Asked = mount.Keys.Asked + 1u,
                },
            }).Requested(new HostRequest.Paste { Number = mount.Keys.Asked }).Handled);

        internal Mount Pasted(uint number, DataTransfer transfer)
            => mount.Keys.Pastes.Find(held => held.Request == number).Map(asked => {
                HitMap map = mount.Laid.Map;
                Seq<(uint Request, Seq<Key> Path, Option<int> Revision)> pending = mount.Keys.Pastes.Filter(held => held.Path != asked.Path || held.Request > number).Strict();
                Mount answered = mount with { Keys = mount.Keys with { Pastes = pending } };
                return asked.Path.Head.Exists(map.Inert) || mount.Keys.Revision(map, asked.Path) != asked.Revision ? answered
                    : answered.Landed(map, asked.Path, transfer).Map(landed => landed with {
                        Keys = landed.Keys with {
                            Pastes = landed.Keys.Pastes.Map(later => later.Path == asked.Path && later.Revision == asked.Revision
                                ? later with { Revision = landed.Keys.Revision(map, asked.Path) } : later).Strict(),
                        },
                    }).IfNone(answered);
            }).IfNone(mount);

        private Option<Mount> Landed(HitMap map, Seq<Key> path, DataTransfer transfer)
            => (transfer is string text && mount.Keys.Focused.Bind(map.Owner).Map(static owner => owner.Path) == map.Owner(path).Map(static owner => owner.Path)
                    ? mount.Edited(map, path, new Gesture.Text(new InputEvent.TextInput.Paste(text))) : Option<Mount>.None)
                || Pointers.Accepted(map.Pastes(path), transfer)
                   .Map(target => target.Answer.Match(
                        Succ: effect => (mount with { Pointers = mount.Pointers with { Refusal = None } }).WithEffects([effect]).Handled,
                        Fail: error => mount with { Pointers = mount.Pointers with { Refusal = Some((target.Path, error)) } }));

        // --- [KEYS]

        internal Mount Keyed(Key pane, InputEvent.Pressed pressed, NodaTime.Duration now) {
            HitMap map = mount.Laid.Map;
            ModifierConvention convention = mount.Theme.Host.Modifiers;
            KeyModifiers modifiers = pressed.Modifiers;
            KeyEquivalent key = pressed.Key.Canonical;
            Mount held = mount.Remodified(modifiers);
            Mount resting = held with { Keys = held.Keys with { Pending = None } };
            Option<InputAction> action = convention.Bindings(key, modifiers).Filter(act => !pressed.Repeated || convention.Repeats(act));
            return (resting.Keys.Recorded(map, pressed, key).Map(recorded => (resting with { Keys = recorded.Next }).WithEffects(recorded.Effects).Handled)
                || resting.Keys.Focused.Bind(focus => map.Owner(focus).Bind(owner => TextKeyed(focus, owner)))
                || (key is ConsoleKey.Escape
                    ? resting.Pointers.Capture.IsSome && resting.Keys.Entering.IsNone ? Some(resting.Cancel().Handled) : Acted()
                    : Triggered() || Acted())
                || key.NumericText(mount.Theme.Host.Format.Culture.NumberFormat)
                    .Bind(text => resting.Numbered(new InputEvent.Inserted(text) { Modifiers = modifiers }, now))).IfNone(resting);

            Option<Mount> Acted() => action.Bind(act => resting.Performed(pane, new InputEvent.Perform(act) { Modifiers = modifiers }));

            Option<Mount> Triggered()
                => PendingChord<Seq<Key>>.Struck(held.Keys.Pending, held.Keys.Held, struck => held.Keys.Chorded(map, pane, struck),
                    pressed, mount.Theme.Host, now, held.Keys.Entering.IsSome, target => Some(map.Owner(target)
                        .Bind(static owner => owner.Interaction is Interaction.Press { Held.IsSome: true } button ? Some((Target: owner.Path, Hold: button.Held)) : None)
                        .IfNone((Target: target, Hold: Option<Func<bool, IO<Unit>>>.None)))).Bind(stroke => {
                            Mount next = held with { Keys = held.Keys with { Held = stroke.Holding, Pending = stroke.Pending } };
                            return stroke.Fired.Match(
                                Some: node => next.Keys.Held.Find(key).Bind(static up => up.Hold)
                                    .Map(hold => next.WithEffects([hold(true)]).Handled)
                                    || next.Addressed(map, new Gesture.Perform(InputAction.Press), node),
                                None: () => Some(next.Handled));
                        });

            Option<Mount> TextKeyed(Seq<Key> focus, InteractionOwner owner) {
                bool editing = owner.Interaction is Interaction.Enter && resting.Keys.Editing(owner.Path).IsSome;
                bool multilineSubmit = editing && owner.Interaction is Interaction.Enter { Text.Settable: true, Rules.Lines: > 1 };
                return (key, modifiers, editing) switch {
                    (ConsoleKey.DownArrow, KeyModifiers.None, _) when owner.Interaction is Interaction.Enter { Rules.Lines: <= 1 } && Listed() is { IsSome: true } listed => listed,
                    (char or ConsoleKey, _, false) when owner.Interaction is not Interaction.Select => None,
                    (ConsoleKey.Backspace, _, true) => Edit(convention.DeleteFor(modifiers, forward: false)),
                    (ConsoleKey.Delete, _, true) => Edit(convention.DeleteFor(modifiers, forward: true)),
                    (char or ConsoleKey, _, true) when convention.Edits.Find(row => Shortcut.Matches(row.Stroke, (key, modifiers), convention)) is { IsSome: true } edit
                        => edit.Bind(row => Edit(row.Command)),
                    (ConsoleKey.Enter, KeyModifiers.None or KeyModifiers.Shift, true) or (ConsoleKey.Escape, _, true) => Acted(),
                    (ConsoleKey.Enter, KeyModifiers.Primary, true) when multilineSubmit => pressed.Repeated ? Some(resting.Handled) : Perform(InputAction.Confirm),
                    (char or ConsoleKey, _, true) when action == Some(InputAction.Paste) => Acted(),
                    (char or ConsoleKey, _, _) when action.Exists(act => act == InputAction.SelectAll || act == InputAction.Copy || (editing && act == InputAction.Cut))
                        => action.Bind(Perform),
                    (char or ConsoleKey, _, true) when key.IsTextKey(modifiers, convention)
                        => resting.NumericEntry(map).IsSome ? None : Some(resting),
                    (ConsoleKey, _, _) when editing || convention.ExtendsSelection(modifiers) => action.Filter(static act => act.Toward.IsSome).Bind(Perform),
                    (char or ConsoleKey or null, _, _) => None,
                };

                Option<Mount> Listed()
                    => map.Triggers.Find(view => view.Opening.Trigger is Trigger.Press && focus.StartsWith(view.Anchor))
                        .Map(view => resting.Laid.Openings.Open.ContainsKey(view.Identity) ? resting.Entered(view) : resting.Toggled(map, view, None));
                Option<Mount> Edit(InputEvent.TextInput command) => resting.Performed(map, owner, focus, new Gesture.Text(command with { Modifiers = modifiers }));
                Option<Mount> Perform(InputAction act) => resting.Performed(map, owner, focus, new Gesture.Perform(act) { Modifiers = modifiers });
            }
        }

        internal Mount Remodified(KeyModifiers modifiers) {
            Mount held = modifiers == mount.Keys.Modifiers ? mount : (mount with { Keys = mount.Keys with { Modifiers = modifiers } }).Unheld(mount.Laid.Map);
            Mount moved = held.Pointers.Tracking.Filter(tracking => tracking.Press.Dragged.IsSome && tracking.Press.Modifiers != modifiers)
                .Map(tracking => (tracking with { Press = tracking.Press with { Modifiers = modifiers } }).Tracked(held))
                .IfNone(held);
            return moved.Dispatch.Taken == mount.Dispatch.Taken ? moved : moved with { Dispatch = moved.Dispatch with { Taken = mount.Dispatch.Taken } };
        }

        internal Mount Unheld(HitMap map, Option<KeyEquivalent> key = default)
            => mount.Keys.Held.Released(key.IsNone, key) switch {
                (_, { IsEmpty: true }) => mount,
                (var holding, var released) => released.Fold(mount with { Keys = mount.Keys with { Held = holding } }, (held, up) => up.Hold.Match(
                    Some: hold => held.WithEffects(hold(false).Cons(map.EnabledInteractionAt(up.Target).Bind(owner =>
                        key.IsSome && owner.Interaction is Interaction.Press { Held.IsSome: true } press ? Some(press.Run(owner.Bounds)) : None).ToSeq())).Handled,
                    None: () => held.Addressed(map, new Gesture.Perform(InputAction.Press), up.Target).IfNone(held))),
            };

        internal Option<Mount> Numbered(InputEvent.Inserted input, NodaTime.Duration now) {
            HitMap map = mount.Laid.Map;
            return (input.Modifiers is KeyModifiers.None or KeyModifiers.Shift && KeyEquivalent.StartsNumber(input.Text, mount.Theme.Host.Format.Culture.NumberFormat)) switch {
                false => None,
                true when mount.Keys.Entering.IsSome => mount.NumericEntry(map).Map(_ => mount.Typed(input)),
                true => from opening in Openings.Numbered(map, mount.Keys.Focused, mount.Pointers.Hover.Head)
                        from next in (mount.Laid.Openings.Open.ContainsKey(opening.Identity) ? mount : mount.Toggled(map, opening, None)).Arranged(now).ToOption()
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

        internal Mount Typed(InputEvent.TextInput input)
            => (from focus in mount.Keys.Focused
                from target in mount.Keys.Entering.Filter(_ => mount.Laid.Openings.Completing.Exists(completion => completion.Holds(focus))).Match(
                    Some: session => mount.Laid.Resolved(session.Field).Filter(field => mount.Keys.Editing(field).IsSome),
                    None: () => Some(focus))
                let held = target == focus ? mount : mount.Refocused(Some(target))
                from edited in held.Edited(held.Laid.Map, target, new Gesture.Text(input))
                select edited).IfNone(mount);

        private Option<TextSession> NumericEntry(HitMap map)
            => mount.Keys.Entering.Filter(session => !session.IsComposing && mount.Laid.Openings.Layers(map).Exists(view =>
                view.Opening.Trigger is Trigger.Typed && view.Pane == session.Pane));
    }
}
