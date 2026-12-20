using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record Mount {

    // --- [DISPATCH]

    private Mount Dispatched(Key pane, InputEvent input, NodaTime.Duration now)
        => input switch {
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin && pointer.Button == PointerButton.Secondary =>
                Pointed(pane, Some(pointer.At), pointer.Modifiers).Performed(pane,
                    new InputEvent.Perform(Act.ShowMenu, new Target.At(pointer.At)) { Modifiers = pointer.Modifiers }),
            InputEvent.Pointer pointer when Pointers.Part.Exists(part => part.Press.Button != pointer.Button) => this,
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin => PointerCapture.Began(Pointed(pane, Some(pointer.At), pointer.Modifiers), pane, pointer, now),
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Cancel => Cancel(),
            InputEvent.Pointer pointer => Pointers.Capture.Fold(Pointed(pane, Some(pointer.At), pointer.Modifiers),
                (held, capture) => capture.Moved(held, pane, pointer, now)),
            InputEvent.Hover hover => hover.At.IsNone && Pointers.Pointer.Exists(at => at.Pane != pane)
                ? this : Pointed(pane, hover.At, hover.Modifiers),
            InputEvent.Scroll scroll => Latch.Received(this, pane, scroll.Phase == EditPhase.Step && scroll.Coasting ? EditPhase.Preview : scroll.Phase, scroll.At,
                new Gesture.Scroll(scroll.At, scroll.Delta) {
                    Modifiers = scroll.Modifiers, Precise = scroll.Precise, IsDirectionInvertedFromDevice = scroll.IsDirectionInvertedFromDevice,
                }, now),
            InputEvent.Magnify magnify => Latch.Received(this, pane, magnify.Phase, magnify.At,
                new Gesture.Magnify(magnify.At, magnify.Amount) { Modifiers = magnify.Modifiers }, now),
            InputEvent.Rotate rotate => Latch.Received(this, pane, rotate.Phase, rotate.At, new Gesture.Rotate(rotate.At, rotate.Radians) { Modifiers = rotate.Modifiers }, now),
            InputEvent.Pressed pressed => Keyed(pane, pressed, now),
            InputEvent.Released released => Unpressed(released),
            InputEvent.Composed composed => Typed(new Gesture.Composing(composed.Marked, composed.Replaced) {
                Modifiers = composed.Modifiers,
                Field = composed.Field,
                Revision = composed.Revision,
                Clauses = composed.Clauses,
                Affinity = composed.Affinity,
            }),
            InputEvent.Inserted inserted => (Keys.Entering.IsSome || inserted.Field.IsSome || inserted.Unmark
                    ? Option<Mount>.None
                    : Numbered(inserted.Text, inserted.Modifiers, now))
                .IfNone(() => Typed(new Gesture.Typed(inserted.Text, inserted.Replaced) {
                    Modifiers = inserted.Modifiers,
                    Field = inserted.Field,
                    Revision = inserted.Revision,
                    Unmark = inserted.Unmark,
                })),
            InputEvent.Unfocused => Blur(),
            InputEvent.FocusRequested focus => Semantic(pane, focus.Element).Filter(static node => !node.Actions.IsEmpty)
                .Map(node => Traversed(node.Path))
                .IfNone(() => VirtualTarget(pane, focus.Element)
                    .Map(target => Refocused(Some(target.Path), Some(target.Item)).Handled).IfNone(this)),
            InputEvent.SelectText selection => (from node in Semantic(pane, selection.Element)
                                                where node.TextPattern(Keys.Entering).IsSome
                                                let focused = Refocused(Some(node.Path))
                                                from edited in focused.Edited(focused.Laid.Map, node.Path,
                                                    new Gesture.EditText(new TextEditCommand.Selection(selection.Start, selection.End)))
                                                select edited).IfNone(this),
            InputEvent.ScrollPosition scroll => Semantic(pane, scroll.Element).Filter(static node => node.Role == AccessRole.ScrollArea)
                .Bind(node => Offset(Laid.Map, node.Path, scroller => Some(scroller.Overflow.Max * (float)scroll.Position))).IfNone(this),
            InputEvent.Assign assign => Semantic(pane, assign.Element).Bind(node => Assigned(node, assign)).IfNone(this),
            InputEvent.Drop drop => Pointed(pane, Some(drop.At), drop.Modifiers).Dropped(pane, drop),
            InputEvent.Perform perform when perform.Act == Act.Cancel && Pointers.Capture.IsSome && Keys.Entering.IsNone => Routed(Pointers.Uncaptured),
            InputEvent.Perform perform => Performed(pane, perform),
            InputEvent.Pasted pasted => Pasted(pasted.Transfer),
            InputEvent.Picked picked => (from path in Laid.Resolved(picked.Field)
                                         from owner in Laid.Map.PartAt(path)
                                         from browse in Optional(owner.Part as Part.Browse)
                                         select WithEffects(picked.Path.Map(browse.Chosen).ToSeq()).Handled).IfNone(this),
        };

    private Mount Performed(Key pane, InputEvent.Perform perform) => Targeted(pane, perform).IfNone(this);

    private Option<AccessibilityNode> Semantic(Key pane, Key element)
        => Laid.Spoken.Find(pane).Bind(tree => tree.Find(element)).Filter(static node => !node.Phase.Has(StyleState.Disabled));

    private Mount Blur() {
        Mount settled = Keys.Entering.Filter(static session => session.Selection.HasMarkedText)
            .Bind(_ => Keys.Focused.Bind(focus => Edited(Laid.Map, focus, new Gesture.EditText(new TextEditCommand.Settle(Commit: true)))))
            .IfNone(this);
        return (settled with { Keys = settled.Keys with { Focus = None, Entering = None, Pending = None } })
            .Unheld(settled.Laid.Map)
            .Cancel();
    }

    private Option<(Seq<Key> Path, Seq<Key> Item)> VirtualTarget(Key pane, Key element)
        => (from tree in Laid.Trees.Find(pane).ToSeq() + Laid.Map.Panes.Map(static held => held.Tree).Filter(tree => tree.Pane != pane)
            where !Laid.Map.Inert(tree.Pane)
            from list in tree.Layout.Bearing(NodeTrait.Listing)
            where list.Visible && !list.Style.Phase.Has(StyleState.Disabled)
            from view in list.View.Case<View.List>().ToSeq()
            let segments = element is Key.Path path && path.Segments.StartsWith(list.Path) ? path.Segments : Seq<Key>()
            let child = segments.At(list.Path.Count).Filter(key => view.Keys.Position(key).IsSome)
            from key in (child || view.Keys.Position(element).Map(_ => element)).ToSeq()
            let item = list.Path.Add(key)
            select (Path: child.IsSome ? segments : item, Item: item)).Head;

    private Option<Mount> Assigned(AccessibilityNode node, InputEvent.Assign input) {
        HitMap map = Laid.Map;
        return input.Text.Match(
            Some: text => map.Owner(node.Path)
                .Filter(owner => owner.Part is Part.Enter { Text.Settable: true, Rules.Secret: false } && !node.Secret(Keys.Entering))
                .Bind(owner => {
                    Mount focused = Refocused(Some(node.Path));
                    return focused.Performed(focused.Laid.Map, owner, node.Path, new Gesture.Typed(text, None) { Assigned = true });
                }),
            None: () => node.RangePattern.Filter(range => range.Settable && double.IsFinite(input.Value) && input.Value >= range.Min && input.Value <= range.Max)
                .Bind(_ => node.Role == AccessRole.ScrollArea
                    ? Offset(map, node.Path, _ => Some((float)input.Value)).Map(static moved => moved.Handled)
                    : from tree in node.Path.Head.Bind(map.Presented)
                      from owner in map.Owner(node.Path)
                      from drag in Optional(owner.Part as Part.Drag)
                      from reply in drag.Assigned(input.Value, new HitTarget(tree, owner, node.Path))
                      select WithEffects(reply.Effects).Handled));
    }

    private Mount Cancel() {
        Mount free = Routed(Pointers.Uncaptured);
        return free.Routed(free.Pointers.Unlatched);
    }

    internal Mount Pointed(Key pane, Option<SKPoint> at, KeyModifiers modifiers) {
        Mount held = Remodified(modifiers);
        return held with { Pointers = held.Pointers.Pointed(at.Map(point => (pane, point))) };
    }

    internal Mount Changed(Reconciliation next)
        => Laid.Trees.Find(next.Tree.Pane).Exists(held => ReferenceEquals(held, next.Tree)) switch {
            true => this,
            false => Arranging(Laid.Applied(next)).Handled,
        };

    internal Mount Replied(Reply reply, Func<Mount, Option<Track>, Mount> routed) => routed(this with { Keys = Keys.Entered(reply.Track) }, reply.Track).WithEffects(reply.Effects).Handled;

    internal Option<Mount> Performed(HitMap map, PartOwner owner, Seq<Key> over, Gesture gesture)
        => (owner.Part, gesture) switch {
            (Part.Browse browse, Gesture.Perform { Act.Activates: true }) => owner.Path.Head.Map(pane =>
                Requested(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            (Part, Gesture) => from tree in owner.Path.Head.Bind(map.Presented)
                               from reply in new HitTarget(tree, owner, over).Performed(Keys.Editing(owner), gesture)
                               let activated = gesture is Gesture.Perform { Act.Activates: true }
                               let keys = reply.ClearedEntering ? Keys with { Entering = None } : Keys.Entered(reply.Track)
                               let held = (this with { Keys = keys })
                                   .Ran(Some(owner.Path).Filter(_ => activated), reply.Effects)
                                   .Copied(gesture, reply)
                                   .Handled
                               select activated && keys.Entering.IsNone ? held.Closed(held.Laid.Openings.Picked(map, owner.Path)) : held,
        };

    private Mount Copied(Gesture gesture, Reply reply)
        => gesture switch {
            Gesture.Perform { Act: var act } when act == Act.Copy || act == Act.Cut => reply.Track.Bind(static track => track.Lifted)
                .Map(lifted => Lifting(lifted.Map(static PaneChange (transfer) => new PaneChange.Copied(transfer)))).IfNone(this),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing or Gesture.EditText => this,
        };

    internal Option<Mount> Chained(HitMap map, Seq<(PartOwner Owner, Seq<Key> Hit)> chain,
        Option<Seq<Key>> over, Act act, Option<SKPoint> at, Func<PartOwner, Seq<Key>, Option<Mount>> ask) {
        Seq<OpenedView> triggered = map.Triggers;
        return over.Bind(target => (from prefix in target.Inits.Rev()
                                    where map.Node(prefix).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))
                                    from held in triggered.Filter(view => view.Anchor == prefix)
                                    where held.Acts.Exists(opens => opens == act)
                                    select (View: held, Depth: prefix.Count)).Head).Match(
            Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth)
                .Choose(link => ask(link.Owner, link.Hit)).Head || Some(Toggled(map, anchored.View, at)),
            None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
    }

    private Mount Dropped(Key pane, InputEvent.Drop drop) {
        (Pointers pointers, Dispatch turn) = Pointers.Dropped(Laid.Map, pane, drop);
        return this with { Pointers = pointers, Dispatch = Dispatch.Combine(turn) };
    }

    private Mount Coasted(NodaTime.Duration now)
        => toSeq(Pointers.Coasts.AsIterable()).Fold(this, (held, coast) => (
                from tree in coast.Key.Head.Bind(held.Laid.Trees.Find)
                let elapsed = now - coast.Value.Start
                let moved = tree.Adjust(coast.Key, _ => coast.Value.From + coast.Value.Distance * (float)coast.Value.Curve.At(elapsed).Map(static at => at.Progress).IfNone(1d))
                let applied = held.Arranging(held.Laid.Applied(moved))
                select (ReferenceEquals(moved.Tree, tree) || coast.Value.Curve.Settled(elapsed)) switch {
                    true => applied with { Pointers = applied.Pointers with { Coasts = applied.Pointers.Coasts.Remove(coast.Key) } },
                    false => applied,
                })
            .IfNone(() => held with { Pointers = held.Pointers with { Coasts = held.Pointers.Coasts.Remove(coast.Key) } }));

    // --- [ACTS]

    private Option<Mount> Targeted(Key pane, InputEvent.Perform perform) {
        HitMap map = Laid.Map;
        Gesture.Perform gesture = new(perform.Act) { Modifiers = perform.Modifiers };
        return perform.Target switch {
            Target.Focused or Target.At or Target.Element or Target.Surface when perform.Act == Act.Cancel && Pointers.Help.IsSome =>
                Pointers.Help.Map(help => (this with { Pointers = Pointers with { Help = None, HelpDismissed = help.Node } }).Handled),
            Target.Focused when perform.Act == Act.Cancel && Keys.Entering.IsSome =>
                Bubbled(map, gesture).Map(next => next.Keys.Entering.IsSome
                    ? next
                    : (next with { Keys = next.Keys with { Focus = None } })
                        .Closed(Laid.Openings.Layers(map).Filter(view => view.Opening.Trigger is Trigger.Typed && Keys.Focused.Exists(view.Holds)))),
            Target.Focused => Bubbled(map, gesture),
            Target.At at => Pointed(at.Point),
            Target.Element element => (Semantic(pane, element.Id)
                || Laid.Spoken.Values.ToSeq().Choose(tree => tree.Find(element.Id)).Find(static node => !node.Phase.Has(StyleState.Disabled)))
                .Bind(node => Addressed(map, gesture, node.Path))
                || (perform.Act == Act.ScrollToVisible
                    ? VirtualTarget(pane, element.Id).Bind(target => map.Tree(target.Item).Map(tree => Changed(tree.Reveal(target.Item)).Handled))
                    : None),
            Target.Surface => perform.Act.SwitchPartially(
                this,
                @default: static (_, _) => Option<Mount>.None,
                next: static held => held.Traversing(None, 1),
                previous: static held => held.Traversing(None, -1)),
        };

        Option<Mount> Pointed(SKPoint point) {
            Seq<Seq<Key>> hits = map.Hit(pane, point);
            return Chained(map, map.Chain(hits), hits.Head, perform.Act, Pointers.Staged(map, pane, point), (owner, over) => Performed(map, owner, over, gesture));
        }
    }

    private Option<Mount> Addressed(HitMap map, Gesture.Perform gesture, Seq<Key> target)
        => gesture.Act.SwitchPartially(
                (Mount: this, Map: map, Target: target),
                @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Offset(held.Map, held.Target, scroller => scroller.Navigated(toward))),
                scrollToVisible: static held => held.Map.Tree(held.Target).Map(tree => held.Mount.Changed(tree.Reveal(held.Target))),
                increment: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value + scroller.Step)),
                decrement: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value - scroller.Step)))
            || Walked(map, target, gesture.Act)
            || Directed(map, gesture, target, map.Owners(target).Take(1));

    private Option<Mount> Bubbled(HitMap map, Gesture.Perform gesture)
        => Keys.Focused.Bind(focus => Walked(map, focus, gesture.Act)
            || Directed(map, gesture, focus, map.Owners(focus)))
            || Defaulted(map, gesture.Act);

    private Option<Mount> Directed(HitMap map, Gesture.Perform gesture, Seq<Key> target, Seq<PartOwner> owners)
        => Chained(map, owners.Map(owner => (owner, target)), Some(target), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture));

    private Option<Mount> Defaulted(HitMap map, Act act)
        => act.SwitchPartially(
            (Mount: this, Map: map),
            @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Keys.Focused.Bind(focus =>
                held.Mount.Offset(held.Map, focus, scroller => scroller.Navigated(toward))) || held.Mount.Navigated(toward)),
            confirm: static held => held.Mount.Confirmed(held.Map),
            cancel: static held => held.Mount.Laid.Openings.Layers(held.Map).Filter(static view => view.Dismisses).Last.Map(view => held.Mount.Closed([view]).Handled),
            paste: static held => (held.Mount.Keys.Focused.Bind(static focus => focus.Head) | held.Mount.Pointers.Pointer.Map(static at => at.Pane))
                .Map(pane => held.Mount.Requested(new PaneChange.Pasting(pane)).Handled),
            next: static held => held.Mount.Traversing(held.Mount.Keys.Focused, 1),
            previous: static held => held.Mount.Traversing(held.Mount.Keys.Focused, -1));

    private Option<Mount> Confirmed(HitMap map) {
        Seq<OpenedView> layers = Laid.Openings.Layers(map);
        return from pane in (layers.Rev().Find(view => Keys.Focused.Exists(view.Holds)) | layers.Last)
                   .Map(static view => view.Pane) | Keys.Focused.Bind(static focus => focus.Head)
               from tree in map.Tree(Seq(pane))
               from target in tree.Layout.Preorder.Find(layout => layout.Style.Phase.Has(StyleState.Primary) && map.EnabledPartAt(layout.Path).IsSome)
               from pressed in Addressed(map, new Gesture.Perform(Act.Press), target.Path)
               select pressed;
    }

    private Option<Mount> Offset(HitMap map, Seq<Key> target, Func<Scroller, Option<float>> moved)
        => from tree in map.Tree(target)
           from scroller in tree.ScrollerAt(target)
           from value in moved(scroller)
           select Changed(tree.Adjust(scroller.Owner, _ => value));

    private Option<Mount> Navigated(Bearing toward)
        => from focus in Keys.Focused
           from target in Laid.Order.Toward(focus, toward)
           select Traversed(target);

    private Option<Mount> Traversing(Option<Seq<Key>> from, int sign) => Laid.Order.Traversed(Stage, from, sign).Map(Traversed);

    private Mount Traversed(Seq<Key> node) => Refocused(Some(node)).Handled;

    private Option<Mount> Walked(HitMap map, Seq<Key> focus, Act act)
        => from toward in act.Toward
           from tree in focus.Head.Bind(map.Presented)
           from layout in tree.Index.Find(focus)
           from plot in layout.View.Case<View.Plotted>().Filter(static plotted => plotted.Crosshair.IsSome)
           let was = Pointers.Nearest.Filter(near => near.Plot == focus).Map(static near => near.Data).IfNone([])
           let read = layout.Preorder.Choose(held =>
               from series in held.View.Key
               from figure in held.View.Inspectable
               let plane = tree.Places.Find(held.Path).Bind(static place => place.Plot).Map(static frame => frame.Plane).IfNone(plot.Plane)
               from datum in figure.Walked(plane, toward, was.Find(series))
               from spoken in Accessible.Joined(held.View.Spoken.Label.ToSeq().Add(figure.Spoken(plane, datum, Laid.Theme.Host.Format)))
               select (Series: series, Datum: datum, Spoken: spoken))
           where !read.IsEmpty
           let entered = Keys.Focused == Some(focus) ? this : Refocused(Some(focus))
           select (entered with {
               Pointers = entered.Pointers with { Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))) },
               Dispatch = entered.Dispatch.Told(tree.Pane, new AccessibilityNotice.Announced(new Key.Path(focus),
                   Laid.Theme.Host.Format.Culture.TextInfo.Listed(read.Map(static held => held.Spoken)), AccessLive.Polite)),
           }).Handled;

    // --- [FOCUS]

    private Mount Refocused(Option<Seq<Key>> node, Option<Seq<Key>> reveal = default) {
        Mount focused = this with { Keys = Keys.Refocused(node.Map(static path => new Focus(path) { Traversed = true })) };
        return (from path in reveal || node
                from tree in Laid.Map.Tree(path)
                where !Laid.Map.Inert(tree.Pane)
                select focused.Changed(tree.Reveal(path))).IfNone(focused);
    }

    internal static Option<Focus> Element(HitMap map, Seq<Key> owner, Seq<Key> over)
        => (over.Inits.Rev().TakeWhile(prefix => prefix.Count >= owner.Count).Find(map.Speaks)
            || map.Node(owner).Bind(layout => (layout.Lead.ToSeq() + layout.Preorder.Map(static held => held.Path))
                .Find(entry => map.Speaks(entry) && map.Owner(entry).Exists(held => held.Path == owner)))).Map(static path => new Focus(path));

    // --- [OPENINGS]

    private Mount Toggled(HitMap map, OpenedView view, Option<SKPoint> at) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Toggled(Laid.Openings.Layers(map), view, at);
        Mount focused = next.Open.ContainsKey(view.Anchor) switch {
            true => this with { Keys = Keys.Refocused(Element(map, view.Anchor, view.Anchor) | Keys.Focus) },
            false => this,
        };
        return (focused with { Laid = focused.Laid with { Openings = next } }).WithEffects(dismissed).Handled;
    }

    internal Mount Closed(Seq<OpenedView> closing) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Closed(closing);
        return (this with { Laid = Laid with { Openings = next } }).WithEffects(dismissed);
    }
}
