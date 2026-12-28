using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Routing {
    internal static Option<Focus> Element(HitMap map, Seq<Key> owner, Seq<Key> over)
        => (over.Inits.Rev().TakeWhile(prefix => prefix.Count >= owner.Count).Find(map.Speaks)
            || map.Node(owner).Bind(layout => (layout.Lead.ToSeq() + layout.Preorder.Map(static held => held.Path))
                .Find(entry => map.Speaks(entry) && map.Owner(entry).Exists(held => held.Path == owner)))).Map(static path => new Focus(path));

    extension(Mount mount) {

        // --- [DISPATCH]

        internal Mount Dispatched(Key pane, InputEvent input, NodaTime.Duration now)
            => input switch {
                InputEvent.Pointer pointer when pointer.Phase == EditPhase.Cancel => mount.Cancel(),
                InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin && pointer.Button == PointerButton.Secondary =>
                    pointer.Location.Match(
                        Some: at => mount.Cancel().Pointed(pane, Some(at), pointer.Modifiers).Performed(pane,
                            new InputEvent.Perform(InputAction.ShowMenu, new EventTarget.At(at)) { Modifiers = pointer.Modifiers }),
                        None: () => mount.Remodified(pointer.Modifiers)),
                InputEvent.Pointer pointer when mount.Pointers.Capture.Exists(capture => capture switch {
                    PointerCapture.Tracking tracking => tracking.Press.Button != pointer.Button,
                    PointerCapture.Handle or PointerCapture.Pane => pointer.Button != PointerButton.Primary,
                }) => mount,
                InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin => pointer.Location.Match(
                    Some: at => PointerCapture.Began(mount.Pointed(pane, Some(at), pointer.Modifiers), pane, pointer with { At = at }, now),
                    None: () => mount.Remodified(pointer.Modifiers)),
                InputEvent.Pointer pointer => pointer.Location.Match(
                    Some: at => {
                        Mount pointed = mount.Pointed(pane, Some(at), pointer.Modifiers);
                        return pointed.Pointers.Capture.Fold(pointed, (held, capture) => capture.Moved(held, pane, pointer with { At = at }, now));
                    },
                    None: () => {
                        Mount held = mount.Remodified(pointer.Modifiers);
                        return pointer.Phase == EditPhase.Commit
                            ? held.Pointers.Capture.Fold(held, (next, capture) => capture.Moved(next, pane, pointer, now))
                            : held;
                    }),
                InputEvent.Hover hover => hover.At.IsNone && mount.Pointers.Pointer.Exists(at => at.Pane != pane)
                    ? mount : mount.Pointed(pane, hover.At, hover.Modifiers),
                InputEvent.Scroll scroll => Latch.Received(mount, pane, scroll.EffectivePhase, scroll.At,
                    new Gesture.Scroll(scroll.At, scroll.Delta) {
                        Modifiers = scroll.Modifiers, Precise = scroll.Precise, IsDirectionInvertedFromDevice = scroll.IsDirectionInvertedFromDevice,
                    }, now),
                InputEvent.Magnify magnify => Latch.Received(mount, pane, magnify.Phase, magnify.At, new Gesture.Magnify(magnify), now),
                InputEvent.Rotate rotate => Latch.Received(mount, pane, rotate.Phase, rotate.At, new Gesture.Rotate(rotate.At, rotate.Radians) { Modifiers = rotate.Modifiers }, now),
                InputEvent.Pressed pressed => mount.Keyed(pane, pressed, now),
                InputEvent.Released released => mount.Unpressed(released),
                InputEvent.TextInput text when (text.Field.IsSome || text.Revision.IsSome)
                    && !mount.Keys.Entering.Exists(session => session.Pane == pane && session.Matches(text.Field, text.Revision)) => mount,
                InputEvent.Inserted { Field.IsNone: true, Unmark: false } inserted when mount.Keys.Entering.IsNone =>
                    mount.Numbered(inserted, now).IfNone(() => mount.Typed(inserted)),
                InputEvent.TextInput text => mount.Typed(text),
                InputEvent.Unfocused => mount.EndInput(unfocused: true),
                InputEvent.FocusRequested focus => mount.Semantic(pane, focus.Element).Filter(static node => node.Focusable)
                    .Map(node => mount.Traversed(node.Path))
                    .IfNone(() => mount.VirtualTarget(pane, focus.Element)
                        .Map(target => mount.Refocused(Some(target.Path), Some(target.Item)).Handled).IfNone(mount)),
                InputEvent.SelectText selection => (from node in mount.Semantic(pane, selection.Element)
                                                    where node.Text(mount.Keys.Entering).Navigable
                                                        && (selection.Revision.IsNone || mount.Keys.Entering.Exists(session =>
                                                            session.Pane == pane && session.Matches(Some(node.FullPath), selection.Revision)))
                                                    let focused = mount.Refocused(Some(node.Path))
                                                    from edited in focused.Edited(focused.Laid.Map, node.Path,
                                                        new Gesture.EditText(new TextEditCommand.Selection(selection)))
                                                    select edited).IfNone(mount),
                InputEvent.ScrollPosition scroll => mount.Semantic(pane, scroll.Element).Filter(static node => node.Role == AccessibilityRole.ScrollArea)
                    .Bind(node => mount.Offset(mount.Laid.Map, node.Path, scroller => Some(scroller.Overflow.Max * (float)scroll.Position))).IfNone(mount),
                InputEvent.Assign assign => mount.Semantic(pane, assign.Element).Bind(node => mount.Assigned(node, assign)).IfNone(mount),
                InputEvent.Drop drop when drop.Phase == EditPhase.Cancel => mount.Remodified(drop.Modifiers).Dropped(pane, drop),
                InputEvent.Drop drop => drop.Location.Match(
                    Some: at => mount.Pointed(pane, Some(at), drop.Modifiers).Dropped(pane, drop with { At = at }),
                    None: () => mount.Remodified(drop.Modifiers)),
                InputEvent.Perform perform when perform.Action == InputAction.Cancel && mount.Pointers.Capture.IsSome && mount.Keys.Entering.IsNone => mount.Routed(mount.Pointers.Uncaptured),
                InputEvent.Perform perform => mount.Performed(pane, perform),
                InputEvent.Invoke invoke => (from node in mount.Semantic(pane, invoke.Element)
                                             where node.NamedActions.Exists(action => action.Command == invoke.Command)
                                             from command in node.Path.Inits.Rev().Choose(mount.Laid.Map.Node)
                                                 .Bind(static layout => CommandState.Named(layout.View.Behavior.Menu)).Find(held => held.Key == invoke.Command)
                                             select mount.Ran(Some(node.Path), [command.Run]).Handled).IfNone(mount),
                InputEvent.Pasted pasted => mount.Pasted(pane, pasted),
                InputEvent.Picked picked => (from path in mount.Laid.Resolved(picked.Field)
                                             from owner in mount.Laid.Map.InteractionAt(path)
                                             from browse in Optional(owner.Interaction as Interaction.Browse)
                                             select mount.WithEffects(picked.Path.Map(browse.Chosen).ToSeq()).Handled).IfNone(mount),
            };

        private Mount Performed(Key pane, InputEvent.Perform perform) => mount.Targeted(pane, perform).IfNone(mount);

        private Option<AccessibilityNode> Semantic(Key pane, Key element)
            => mount.Laid.Accessibility.Find(pane).Bind(tree => tree.Find(element)).Filter(static node => !node.Phase.Has(StyleState.Disabled));

        private Mount SettleMarked()
            => mount.Keys.Entering.Filter(static session => session.IsComposing)
                .Bind(_ => mount.Keys.Focused.Bind(focus => mount.Edited(mount.Laid.Map, focus, new Gesture.EditText(new TextEditCommand.Settle(Commit: true)))))
                .IfNone(mount);

        internal Mount EndInput(bool unfocused) {
            Mount settled = mount.SettleMarked();
            Mount ended = (settled with { Keys = settled.Keys with { Focus = unfocused ? None : settled.Keys.Focus, Entering = None, Pending = None, Recording = None } })
                .WithEffects(settled.Keys.Recording.Map(static recording => recording.Track.Cancelled()).IfNone([]));
            return unfocused ? ended.Unheld(ended.Laid.Map).Cancel() : ended.Cancel().Unheld(ended.Laid.Map);
        }

        private Option<(Seq<Key> Path, Seq<Key> Item)> VirtualTarget(Key pane, Key element)
            => (from tree in mount.Laid.Trees.Find(pane).ToSeq() + mount.Laid.Map.Panes.Map(static held => held.Tree).Filter(tree => tree.Pane != pane)
                where !mount.Laid.Map.Inert(tree.Pane)
                from list in tree.Layout.Bearing(NodeTrait.Listing)
                where list.Visible && !list.Style.Phase.Has(StyleState.Disabled)
                from view in list.View.Case<View.List>().ToSeq()
                let owner = new Key.Path(list.Path).Segments
                let inside = element is Key.Path path && path.Segments.StartsWith(owner) ? path.Segments.Skip(owner.Count) : Seq<Key>()
                let entry = mount.Laid.Map.Owner(list.Path).Bind(static held => Optional(held.Interaction as Interaction.Choose))
                    .Filter(choose => choose.Keys.Exists(element.Equals)).Map(choose => choose.Entry(element)).IfNone(element)
                from key in (view.Keys.Find(key => !inside.IsEmpty && inside.StartsWith(new Key.Path([key]).Segments)) || view.Keys.Find(entry.Equals)).ToSeq()
                let item = list.Path.Add(key)
                select (Path: inside.IsEmpty && key != element ? item.Add(element) : item + inside.Skip(new Key.Path([key]).Segments.Count), Item: item)).Head;

        private Option<Mount> Assigned(AccessibilityNode node, InputEvent.Assign input) {
            HitMap map = mount.Laid.Map;
            return input.Value switch {
                string text => map.Owner(node.Path)
                    .Filter(owner => owner.Interaction is Interaction.Enter { Text.Settable: true, Rules.Secret: false } && !node.Properties.Secret)
                    .Bind(owner => {
                        Mount focused = mount.Refocused(Some(node.Path));
                        return focused.Performed(focused.Laid.Map, owner, node.Path, new Gesture.EditText(new TextEditCommand.Assign(text)));
                    }),
                double value => node.WritableRange.Bind(range => node.Role == AccessibilityRole.ScrollArea
                    ? mount.Offset(map, node.Path, _ => range.Accepts(value) ? Some((float)value) : None).Map(static moved => moved.Handled)
                    : Answered(mount, aim => aim.Owner.Interaction is Interaction.Drag drag
                        ? drag.On(aim).Bind(held => range.Accepts(value) ? held.Assigned(value) : Some(held.Refused(value, range))) : None)),
                SelectionChange change => Answered(mount.Refocused(Some(node.Path)), aim => aim.Owner.Interaction is Interaction.Choose choose ? new KeyChoice(choose, aim).Changed(change) : None),
                null => None,
            };

            Option<Mount> Answered(Mount held, Func<HitTarget, Option<Reply>> read)
                => from tree in node.Path.Head.Bind(held.Laid.Map.Presented)
                   from reply in held.Laid.Map.Owners(node.Path).Choose(owner => read(new HitTarget(tree, owner, node.Path))).Head
                   select held.Replied(reply);
        }

        internal Mount Cancel() {
            Mount free = mount.Routed(mount.Pointers.Uncaptured);
            return free.Routed(free.Pointers.Unlatched);
        }

        internal Mount Pointed(Key pane, Option<SKPoint> at, KeyModifiers modifiers) {
            Mount held = mount.Remodified(modifiers);
            return held with { Pointers = held.Pointers.Pointed(at.Map(point => (pane, point))) };
        }

        internal Mount Changed(Reconciliation next)
            => mount.Laid.Trees.Find(next.Tree.Pane).Exists(held => ReferenceEquals(held, next.Tree)) switch {
                true => mount,
                false => mount.Arranging(mount.Laid.Applied(next)).Handled,
            };

        internal Mount Replied(Reply reply, Option<Seq<Key>> busy = default) {
            Option<TextSession> entering = reply.ClearedEntering ? None : reply.Track.Bind(static held => held.Entering) || mount.Keys.Entering;
            Mount answered = mount with { Keys = mount.Keys with { Entering = entering } };
            Mount owned = answered.Pointers.Tracking.Exists(tracking => !tracking.Current(entering)) ? answered.Routed(answered.Pointers.Uncaptured) : answered;
            return owned.Ran(busy, reply.Effects).Handled;
        }

        internal Option<Mount> Performed(HitMap map, InteractionOwner owner, Seq<Key> over, Gesture gesture)
            => (owner.Interaction, gesture) switch {
                (Interaction.Browse browse, Gesture.Perform { Action.Activates: true }) => owner.Path.Head.Map(pane =>
                    mount.Requested(new HostRequest.Browse(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
                (Interaction, Gesture) => from tree in owner.Path.Head.Bind(map.Presented)
                                          from reply in mount.Keys.Editing(owner).Performed(gesture with { Convention = mount.Theme.Host.Modifiers }, new HitTarget(tree, owner, over))
                                          let activated = gesture is Gesture.Perform { Action.Activates: true } ? Some(owner.Path) : None
                                          let held = mount.Replied(reply, activated).Copied(gesture, reply)
                                          select activated.IsSome ? held.Picked(map, owner.Path) : held,
            };

        private Mount Copied(Gesture gesture, Reply reply)
            => gesture switch {
                Gesture.Perform { Action: var act } when act == InputAction.Copy || act == InputAction.Cut => reply.Track.Bind(static track => track.Lifted)
                    .Map(lifted => mount.Lifting(lifted.Transfer.Map(static HostRequest (transfer) => new HostRequest.Copy(transfer)))).IfNone(mount),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Text or Gesture.EditText => mount,
            };

        internal Option<Mount> Chained(HitMap map, Seq<(InteractionOwner Owner, Seq<Key> Hit)> chain,
            Option<Seq<Key>> over, InputAction act, Option<SKPoint> at, Func<InteractionOwner, Seq<Key>, Option<Mount>> ask) {
            Seq<OpenedView> triggered = map.Triggers;
            bool opens = act == mount.SubmenuAct(open: true);
            bool closes = act == mount.SubmenuAct(open: false);
            return over.Bind(target => (from prefix in target.Inits.Rev()
                                        where map.Node(prefix).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))
                                        from held in triggered.Filter(view => view.Anchor == prefix)
                                        let shown = mount.Laid.Openings.Open.ContainsKey(held.Identity)
                                        let submenu = held.IsSubmenu && (opens || (closes && shown))
                                        where submenu || held.Acts.Exists(act.Equals)
                                        select (View: held, Depth: prefix.Count, Submenu: submenu, Shown: shown)).Head).Match(
                Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth)
                    .Choose(link => ask(link.Owner, link.Hit)).Head
                    || Some((anchored.Submenu && closes, anchored.Submenu && anchored.Shown && !mount.Laid.Openings.Hovered.Contains(anchored.View.Identity)) switch {
                        (true, _) => mount.Closed([anchored.View]).Handled,
                        (false, true) => mount.Entered(anchored.View),
                        (false, false) => mount.Toggled(map, anchored.View, at),
                    }),
                None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
        }

        private Mount Dropped(Key pane, InputEvent.Drop drop) {
            (Pointers pointers, Dispatch turn) = mount.Pointers.Dropped(mount.Laid.Map, pane, drop);
            return mount with { Pointers = pointers, Dispatch = mount.Dispatch.Combine(turn) };
        }

        internal Mount Coasted(NodaTime.Duration now)
            => toSeq(mount.Pointers.Coasts.AsIterable()).Fold(mount, (held, coast) => (
                    from tree in coast.Key.Head.Bind(held.Laid.Trees.Find)
                    let elapsed = now - coast.Value.Start
                    let moved = tree.Adjust(coast.Key, _ => coast.Value.From + coast.Value.Distance * (float)coast.Value.Curve.At(elapsed).Map(static at => at.Progress).IfNone(1d))
                    let applied = held.Arranging(held.Laid.Applied(moved))
                    select (ReferenceEquals(moved.Tree, tree) || coast.Value.Curve.Settled(elapsed)) switch {
                        true => applied with { Pointers = applied.Pointers with { Coasts = applied.Pointers.Coasts.Remove(coast.Key) } },
                        false => applied,
                    })
                .IfNone(() => held with { Pointers = held.Pointers with { Coasts = held.Pointers.Coasts.Remove(coast.Key) } }));

        // --- [ACTIONS]

        internal Option<Mount> Targeted(Key pane, InputEvent.Perform perform) {
            HitMap map = mount.Laid.Map;
            Gesture.Perform gesture = new(perform.Action) { Modifiers = perform.Modifiers };
            return perform.Target switch {
                EventTarget.Focused or EventTarget.At or EventTarget.Element or EventTarget.Surface when perform.Action == InputAction.Cancel && mount.Pointers.Help.IsSome =>
                    mount.Pointers.Help.Map(help => (mount with { Pointers = mount.Pointers with { Help = None, HelpDismissed = help.Node } }).Handled),
                EventTarget.Focused when perform.Action == InputAction.Cancel && mount.Laid.Openings.Listing(map) is { IsSome: true } listed =>
                    listed.Map(view => mount.Closed([view]).Handled),
                EventTarget.Focused when perform.Action == InputAction.Cancel && mount.Keys.Entering.IsSome =>
                    mount.Bubbled(map, gesture).Map(next => next.Keys.Entering.IsSome
                        ? next
                        : (next with { Keys = next.Keys with { Focus = None } })
                            .Closed(mount.Laid.Openings.Layers(map).Filter(view => view.Opening.Trigger is Trigger.Typed && mount.Keys.Focused.Exists(view.Holds)))),
                EventTarget.Focused => mount.Bubbled(map, gesture),
                EventTarget.At => perform.Target.Location.Bind(Pointed),
                EventTarget.Element element => (mount.Semantic(pane, element.Id)
                    || mount.Laid.Accessibility.Values.ToSeq().Choose(tree => tree.Find(element.Id)).Find(static node => !node.Phase.Has(StyleState.Disabled)))
                    .Bind(node => mount.Addressed(map, gesture, node.Path))
                    || (perform.Action == InputAction.ScrollToVisible
                        ? mount.VirtualTarget(pane, element.Id).Bind(target => map.Tree(target.Item).Map(tree => mount.Changed(tree.Reveal(target.Item)).Handled))
                        : None),
                EventTarget.Surface => perform.Action.SwitchPartially(
                    mount,
                    @default: static (_, _) => Option<Mount>.None,
                    next: static held => held.Traversing(None, 1),
                    previous: static held => held.Traversing(None, -1)),
            };

            Option<Mount> Pointed(SKPoint point) {
                Seq<Seq<Key>> hits = map.Hit(pane, point);
                return mount.Chained(map, map.Chain(hits), hits.Head, perform.Action, Pointers.Staged(map, pane, point), (owner, over) => mount.Performed(map, owner, over, gesture));
            }
        }

        internal Option<Mount> Addressed(HitMap map, Gesture.Perform gesture, Seq<Key> target)
            => gesture.Action.SwitchPartially(
                    (Mount: mount, Map: map, Target: target),
                    @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Offset(held.Map, held.Target, scroller => scroller.Navigated(toward))),
                    scrollToVisible: static held => held.Map.Tree(held.Target).Map(tree => held.Mount.Changed(tree.Reveal(held.Target))),
                    increment: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value + scroller.Step)),
                    decrement: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value - scroller.Step)),
                    paste: static held => held.Mount.Refocused(Some(held.Target)).Pasting(held.Target))
                || mount.Walked(map, target, gesture.Action)
                || (map.Owner(target).Exists(static owner => owner.Interaction is Interaction.Enter), gesture.Action.Activates) switch {
                    (true, true) => mount.Refocused(Some(target)).Directed(map, gesture, target,
                        gesture.Action == InputAction.Press && map.Triggers.Exists(view => target.StartsWith(view.Anchor) && view.Acts.Exists(gesture.Action.Equals))
                            ? [] : map.Owners(target).Take(1)),
                    _ => mount.Directed(map, gesture, target, map.Owners(target).Take(1)),
                };

        private Option<Mount> Bubbled(HitMap map, Gesture.Perform gesture)
            => mount.Keys.Focused.Bind(focus => mount.Walked(map, focus, gesture.Action)
                || mount.Directed(map, gesture, focus, map.Owners(focus)))
                || mount.Defaulted(map, gesture.Action);

        private Option<Mount> Directed(HitMap map, Gesture.Perform gesture, Seq<Key> target, Seq<InteractionOwner> owners)
            => mount.Chained(map, owners.Map(owner => (owner, target)), Some(target), gesture.Action, None, (owner, over) => mount.Performed(map, owner, over, gesture));

        private Option<Mount> Defaulted(HitMap map, InputAction act)
            => act.SwitchPartially(
                (Mount: mount, Map: map),
                @default: static (held, act) => (act == held.Mount.SubmenuAct(open: false)
                        ? held.Mount.Laid.Openings.Layers(held.Map)
                            .Filter(view => view.Dismisses && view.IsSubmenu && held.Mount.Keys.Focused.Exists(view.Holds))
                            .Last.Map(view => held.Mount.Closed([view]).Handled)
                        : Option<Mount>.None)
                    || act.Toward.Bind(toward => held.Mount.Keys.Focused.Bind(focus =>
                        held.Mount.Offset(held.Map, focus, scroller => scroller.Navigated(toward))) || held.Mount.Navigated(toward)),
                confirm: static held => held.Mount.Confirmed(held.Map),
                cancel: static held => held.Mount.Laid.Openings.Layers(held.Map).Filter(static view => view.Dismisses).Last.Map(view => held.Mount.Closed([view]).Handled),
                copy: static held => from path in held.Mount.Keys.Focused || held.Mount.Pointers.Hover.Head
                                     from tree in held.Map.Tree(path)
                                     from lift in Lift.At(tree, path)
                                     select held.Mount.Lifting(lift.Payload(path.Last.ToSeq()).Map(static HostRequest (transfer) => new HostRequest.Copy(transfer))).Handled,
                paste: static held => (held.Mount.Keys.Focused || held.Mount.Pointers.Hover.Head).Bind(path => held.Mount.Pasting(path)),
                next: static held => held.Mount.Traversing(held.Mount.Keys.Focused, 1),
                previous: static held => held.Mount.Traversing(held.Mount.Keys.Focused, -1));

        private InputAction SubmenuAct(bool open)
            => mount.Theme.Host.Format.Culture.TextInfo.IsRightToLeft == open ? InputAction.Left : InputAction.Right;

        private Option<Mount> Confirmed(HitMap map) {
            Seq<OpenedView> layers = mount.Laid.Openings.Layers(map);
            return from pane in (layers.Rev().Find(view => mount.Keys.Focused.Exists(view.Holds)) | layers.Last)
                       .Map(static view => view.Pane) | mount.Keys.Focused.Bind(static focus => focus.Head)
                   from tree in map.Tree(Seq(pane))
                   from target in tree.Layout.Preorder.Find(layout => layout.Style.Phase.Has(StyleState.Primary) && map.EnabledInteractionAt(layout.Path).IsSome)
                   from pressed in mount.Addressed(map, new Gesture.Perform(InputAction.Press), target.Path)
                   select pressed;
        }

        private Option<Mount> Offset(HitMap map, Seq<Key> target, Func<Scroller, Option<float>> moved)
            => from tree in map.Tree(target)
               from scroller in tree.ScrollerAt(target)
               from value in moved(scroller)
               select mount.Changed(tree.Adjust(scroller.Owner, _ => value));

        private Option<Mount> Navigated(Bearing toward)
            => from focus in mount.Keys.Focused
               from target in mount.Laid.Order.Toward(focus, toward)
               select mount.Traversed(target);

        private Option<Mount> Traversing(Option<Seq<Key>> from, int sign) => mount.Laid.Order.Traversed(mount.Stage, from, sign).Map(node => mount.Traversed(node));

        private Mount Traversed(Seq<Key> node) => mount.Refocused(Some(node)).Handled;

        private Option<Mount> Walked(HitMap map, Seq<Key> focus, InputAction act)
            => from toward in act.Toward
               from tree in focus.Head.Bind(map.Presented)
               from layout in tree.Index.Find(focus)
               from plot in layout.View.Case<View.Plotted>().Filter(static plotted => plotted.Crosshair.IsSome)
               let was = mount.Pointers.Nearest.Filter(near => near.Plot == focus).Map(static near => near.Data).IfNone([])
               let read = layout.Preorder.Choose(held =>
                   from series in held.View.Key
                   from figure in held.View.Inspectable
                   let plane = tree.Places.Find(held.Path).Bind(static place => place.Plot).Map(static frame => frame.Plane).IfNone(plot.Plane)
                   from datum in figure.Walked(plane, toward, was.Find(series))
                   from spoken in AccessibilityProperties.Joined(held.View.Accessibility.Label.ToSeq().Add(figure.Spoken(plane, datum, mount.Laid.Theme.Host.Format)))
                   select (Series: series, Datum: datum, Spoken: spoken))
               where !read.IsEmpty
               let entered = mount.Keys.Focused == Some(focus) ? mount : mount.Refocused(Some(focus))
               select (entered with {
                   Pointers = entered.Pointers with { Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))) },
                   Dispatch = entered.Dispatch.Requesting(new HostRequest.Announce(new Key.Path(focus),
                       mount.Laid.Theme.Host.Format.Listed(read.Map(static held => held.Spoken)), LiveRegion.Polite)),
               }).Handled;

        internal Mount Refocused(Option<Seq<Key>> node, Option<Seq<Key>> reveal = default) {
            Mount focused = mount with { Keys = mount.Keys.Refocused(node.Map(static path => new Focus(path) { Traversed = true })) };
            return (from path in reveal || node
                    from tree in mount.Laid.Map.Tree(path)
                    where !mount.Laid.Map.Inert(tree.Pane)
                    select focused.Changed(tree.Reveal(path))).IfNone(focused);
        }

        // --- [OPENINGS]

        internal Mount Toggled(HitMap map, OpenedView view, Option<SKPoint> at) {
            (Openings next, Seq<IO<Unit>> dismissed) = mount.Laid.Openings.Toggled(map, view, at);
            Mount focused = next.Open.ContainsKey(view.Identity) switch {
                true => mount with {
                    Keys = mount.Keys.Refocused(Element(map, view.Anchor, view.Anchor)
                        | (mount.Keys.Focused.Exists(focus => focus.StartsWith(view.Anchor)) ? Some(new Focus(view.Anchor)) : mount.Keys.Focus))
                },
                false => mount,
            };
            return (focused with { Laid = focused.Laid with { Openings = next } }).WithEffects(dismissed).Handled;
        }

        internal Mount Entered(OpenedView view)
            => mount.Laid.Order.Entered(view).Map(path => mount with { Keys = mount.Keys.Refocused(Some(new Focus(path))) }).IfNone(mount).Handled;

        internal Mount Picked(HitMap map, Seq<Key> owner) {
            Seq<OpenedView> picked = mount.Keys.Entering.Exists(session => session.Field == new Key.Path(owner)) ? [] : mount.Laid.Openings.Picked(map, owner);
            Mount closed = mount.Closed(picked, settled: owner);
            return mount.Laid.Openings.Completing.Exists(completion => picked.Exists(view => view.Identity == completion.Anchor))
                ? closed with { Keys = closed.Keys with { Entering = None } } : closed;
        }

        internal Mount Closed(Seq<OpenedView> closing, Seq<Key> settled = default) {
            (Openings next, Seq<IO<Unit>> dismissed) = mount.Laid.Openings.Closed(mount.Laid.Map, closing, settled);
            return (mount with { Laid = mount.Laid with { Openings = next } }).WithEffects(dismissed);
        }
    }
}
