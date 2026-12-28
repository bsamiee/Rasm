using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record PointerCapture {
    internal sealed record Interaction(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit) {
        internal bool Opened { get; init; }
        internal bool Rested { get; init; }
        internal Seq<IO<Unit>> Released { get; init; }
        internal Option<Interactions.Interaction.Select> Flow { get; init; }

        internal bool Current(Option<TextSession> entering)
            => Track.Entering.ForAll(text => entering.Exists(session => session.Pane == text.Pane && session.Matches(Some(text.Field), Some(text.Revision))));

        internal bool OwnedInteraction(HitMap map, Option<TextSession> entering)
            => Current(entering) && Flow.Match(
                Some: flow => Owner.Head.Bind(map.Presented).Exists(flow.HasVisibleSlice),
                None: () => map.EnabledInteractionAt(Owner).Exists(owner => Track.Entering.IsNone || owner.Interaction is Interactions.Interaction.Enter));

        internal Mount Tracked(Mount mount) {
            Reply reply = Track.Moved(Press with { Tree = Owner.Head.Bind(mount.Laid.Map.Presented) });
            return (mount with { Pointers = mount.Pointers with { Capture = reply.Track.Map<PointerCapture>(live => this with { Track = live }) } })
                .Replied(reply.Track.IsSome ? reply : reply with { Effects = reply.Effects + Released });
        }

        internal static Reply Began(Gesture.Press press, HitTarget aim, IO<Unit> activate)
            => new([], Some(new Track(_ => Began(press, aim, activate),
                gesture => gesture is Gesture.Press up && (up.At == press.From || up.Dragged.IsNone) && aim.Hits(up.At) ? [activate] : [],
                static () => [])));

        internal static Option<IO<Unit>> Activation(Gesture.Press press, HitTarget aim)
            => press.Clicks is not 2 ? None : aim.Owner.Interaction switch {
                Interactions.Interaction.Press button => button.Activated.Map(run => run(aim.Owner.Bounds)),
                Interactions.Interaction.Choose choose => from run in choose.Activated
                                                          from tile in choose.Tiles(aim.Owner.Layout).Find(tile => aim.Hit.StartsWith(tile.Layout.Path))
                                                          select run(tile.Key),
                Interactions.Interaction.Drag drag => drag.Activated.Map(run => run(aim.Owner.Bounds)),
                Interactions.Interaction.Navigate or Interactions.Interaction.Trace or Interactions.Interaction.Select
                    or Interactions.Interaction.Enter or Interactions.Interaction.Chord or Interactions.Interaction.Browse => None,
            };
    }

    internal sealed record Handle(Seq<Key> Owner, SKPoint From, float Start) : PointerCapture(Owner, Owner);

    internal sealed record Pane(Seq<Key> Owner, SKPoint From, PaneFrame Start, Option<UnitPoint> Edge) : PointerCapture(Owner, Owner) {
        internal SKRect Frame { get; init; } = Start.Frame;

        internal UnitPoint At => new(Share(Frame.Left - Start.Room.Left, Start.Room.Width - Frame.Width), Share(Frame.Top - Start.Room.Top, Start.Room.Height - Frame.Height));

        internal Option<float> Width => Edge.Map(_ => Frame.Width);

        internal CursorShape Cursor => Edge.Match(Some: static _ => CursorShape.Resizing(PhysicalAxis.Horizontal), None: static () => CursorShape.Move);

        internal Pane Dragged(SKPoint at, float least)
            => this with {
                Frame = Edge.Map(edge => (float)edge.X switch {
                    < 0.5f => new SKRect(float.Min(Start.Frame.Left + at.X - From.X, Start.Frame.Right - least), Start.Frame.Top, Start.Frame.Right, Start.Frame.Bottom),
                    _ => new SKRect(Start.Frame.Left, Start.Frame.Top, float.Max(Start.Frame.Right + at.X - From.X, Start.Frame.Left + least), Start.Frame.Bottom),
                })
                    .IfNone(() => SKRect.Create(Start.Frame.Location + (at - From), Start.Frame.Size)),
            };

        private static Fraction Share(float offset, float room)
            => room switch {
                > 0f => Fraction.Clamped(offset / room),
                _ => Fraction.MinValue,
            };
    }

    internal Seq<Key> Owner { get; }
    internal Seq<Key> Hit { get; }

    private PointerCapture(Seq<Key> owner, Seq<Key> hit) => (Owner, Hit) = (owner, hit);

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Interaction part => part.Released + part.Track.Cancelled(),
            Handle or Pane => [],
        };

    internal bool Owned(HitMap map, Option<TextSession> entering)
        => Owner.Head.Exists(pane => !map.Inert(pane)) && this switch {
            Interaction part => part.OwnedInteraction(map, entering),
            Handle handle => map.ScrollerAt(handle.Owner).IsSome,
            Pane grip => grip.Owner.Head.Exists(pane => map.Frame(pane).IsSome),
        };

    // --- [CAPTURE]

    internal static Mount Began(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        SKPoint at = pointer.At;
        Mount dismissed = mount.Routed((mount.Pointers.Dismissed with { Coasts = [] }).Uncaptured);
        Seq<OpenedView> outside = mount.Laid.Openings.Layers(map).Filter(static held => held.Dismisses).Rev().TakeWhile(held => !(held.Pane == pane
            || ((held.Acts.IsEmpty || held.Acts.Exists(static act => act == InputAction.Press)) && map.Tree(held.Anchor)
                .Exists(tree => tree.Pane == pane && tree.Frame(held.Anchor).Exists(frame => frame.Contains(at)))))).Strict();
        Mount ready = outside.IsEmpty ? dismissed : dismissed.Closed(outside).Handled;
        return outside.Exists(static held => held.Opening.Tier == Tier.Modal) ? ready : Engaged(ready, pane, pointer, now);
    }

    private static Mount Engaged(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        SKPoint at = pointer.At;
        Seq<Seq<Key>> hits = map.Hit(pane, at);
        Option<(PaneFrame Frame, PaneTree Tree)> movable = mount.Laid.Movable(pane).Filter(_ => pointer.Button == PointerButton.Primary);
        return (movable.Bind(held => Pointers.Edge(held.Frame, held.Tree, at).Map(edge => Grabbed(held.Frame, Some(edge))))
            || (from top in hits.Head
                from scroller in Pointers.Thumb(map, top)
                select (mount with { Pointers = mount.Pointers with { Capture = new Handle(top, at, scroller.Value) } }).Handled)
            || mount.Chained(map, map.Chain(hits), hits.Head, InputAction.Press, Pointers.Staged(map, pane, at), (owner, over) => Pressed(mount, owner, over, pointer, now))
            || (from over in hits.Head
                from field in map.Node(over).Filter(static layout => layout.View.Style.Role.Exists(static role => role.Is(StyleRole.Field)))
                from entry in field.Preorder.Choose(layout => map.EnabledInteractionAt(layout.Path))
                    .Find(static owner => owner.Interaction is Interactions.Interaction.Enter or Interactions.Interaction.Select)
                from pressed in Pressed(mount, entry, entry.Path, pointer, now)
                select pressed)
            || movable.Map(held => Grabbed(held.Frame, None))).IfNone(mount);

        Mount Grabbed(PaneFrame frame, Option<UnitPoint> edge) => (mount with { Pointers = mount.Pointers with { Capture = new Pane(Seq(pane), frame.Frame.Location + at, frame, edge) } }).Handled;
    }

    private static Option<Mount> Pressed(Mount mount, InteractionOwner owner, Seq<Key> over, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        Mount focused = mount with { Keys = mount.Keys.Refocused(Routing.Element(map, owner.Path, over)) };
        return owner.Interaction switch {
            Interactions.Interaction.Browse browse => owner.Path.Head.Map(pane =>
                focused.Requested(new HostRequest.Browse(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            Interactions.Interaction.Press or Interactions.Interaction.Choose or Interactions.Interaction.Drag or Interactions.Interaction.Navigate
                or Interactions.Interaction.Trace or Interactions.Interaction.Select or Interactions.Interaction.Enter or Interactions.Interaction.Chord
                => from tree in owner.Path.Head.Bind(map.Presented)
                   let trail = owner.Interaction switch {
                       Interactions.Interaction.Trace => true,
                       Interactions.Interaction.Choose choose => choose.Marquee == Marquee.Lasso,
                       Interactions.Interaction.Drag drag => drag.RecordsTrail,
                       Interactions.Interaction.Navigate or Interactions.Interaction.Press or Interactions.Interaction.Chord
                           or Interactions.Interaction.Select or Interactions.Interaction.Enter or Interactions.Interaction.Browse => false,
                   }
                   let press = new Gesture.Press(pointer.At, None, pointer.Button, pointer.Clicks) {
                       Convention = mount.Theme.Host.Modifiers,
                       Modifiers = pointer.Modifiers,
                       RecordsTrail = trail,
                       Trail = trail ? [new StrokePoint(pointer.At, now) { Stylus = pointer.Stylus }] : [],
                   }
                   let aim = new HitTarget(tree, owner with { Interaction = mount.Keys.Editing(owner) }, over)
                   let held = owner.Interaction is Interactions.Interaction.Press button ? button.Held : Option<Func<bool, IO<Unit>>>.None
                   from reply in Interaction.Activation(press, aim).Map(run => Interaction.Began(press, aim, run)) || aim.Began(press)
                   select (focused with {
                       Pointers = focused.Pointers with {
                           Capture = reply.Track.Map<PointerCapture>(live => new Interaction(owner.Path, over, press, live) {
                               Released = held.Map(run => run(false)).ToSeq(),
                               Flow = owner.Interaction is Interactions.Interaction.Select flow && owner.Layout.TextNode.Exists(text => flow.Includes(text.Written.Content))
                                   && flow.HasVisibleSlice(tree) ? Some(flow) : None,
                           }),
                       },
                   }).Replied(reply with { Effects = held.Map(run => run(true)).ToSeq() + reply.Effects }),
        };
    }

    // --- [MOVEMENT]

    internal Mount Moved(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        Mount held = pointer.Phase == EditPhase.Commit ? mount with { Pointers = mount.Pointers with { Capture = None } } : mount;
        return this switch {
            Interaction part => Dragged(held, pane, part, pointer, now),
            Handle handle => (from at in pointer.Location
                              from tree in handle.Owner.Head.Bind(held.Laid.Trees.Find)
                              from scroller in tree.ScrollerAt(handle.Owner)
                              select held.Changed(tree.Adjust(scroller.Owner, _ => handle.Start + scroller.ThumbRatio
                                  * scroller.Axis.Of(at - handle.From)))).IfNone(held).Handled,
            Pane grip => Shifted(held, pane, grip, pointer, now),
        };
    }

    private static Mount Shifted(Mount mount, Key pane, Pane grip, InputEvent.Pointer pointer, NodaTime.Duration now) {
        StageLayout laid = mount.Laid;
        Pane moved = pointer.Location.Bind(at => Pointers.Staged(laid.Map, pane, at))
            .Map(at => grip.Dragged(at, grip.Owner.Head.Bind(laid.Trees.Find).Map(static tree => tree.Layout.Least.Value).IfNone(0f)))
            .IfNone(grip);
        return (pointer.Phase == EditPhase.Commit) switch {
            false => (mount with { Pointers = mount.Pointers with { Capture = moved } }).Arranged(now).IfFail(mount).Handled,
            true => (from key in moved.Owner.Head
                     from content in laid.Content(key)
                     from floating in Optional(content.Place as Place.Floating)
                     let kept = content with {
                         Place = floating with { At = [moved.At] },
                         Width = moved.Width.Map(static width => (Sizing)new Sizing.Fixed(new StyleLength(width))).IfNone(content.Width),
                     }
                     let next = mount with { Laid = laid.Resized(kept) }
                     select next.Arranged(now).IfFail(next)
                         .WithEffects(content.Layout.Map(held => held.Edited(new Edit<SessionLayout>(EditPhase.Commit, layout => layout with {
                             Moved = layout.Moved.AddOrUpdate(key, moved.At),
                             Sized = moved.Width.Fold(layout.Sized, (sized, width) => sized.AddOrUpdate(key, width)),
                         }))).ToSeq())).IfNone(mount).Handled,
        };
    }

    private static Mount Dragged(Mount mount, Key pane, Interaction part, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        float slop = map.Node(part.Owner).Map(static layout => layout.Style[LengthProperty.Slop]).IfNone(0f);
        Gesture.Press press = part.Press.Updated(pointer.At, pointer.Stylus, slop, now) with { Modifiers = pointer.Modifiers, Ended = pointer.Phase == EditPhase.Commit };
        return press switch {
            { Ended: true } => Released(),
            var same when same == part.Press => mount.Handled,
            _ => Exited((part with { Press = press }).Tracked(mount)),
        };

        Mount Released() {
            Gesture.Press last = press with { Tree = part.Owner.Head.Bind(map.Presented) };
            Reply ended = !part.Opened && part.Track.Entering.IsSome ? part.Track.Moved(last) : new Reply([], Some(part.Track));
            Mount moved = mount.Replied(ended, Some(part.Owner));
            Seq<IO<Unit>> released = part.Opened ? part.Track.Cancelled() : ended.Track.Map(live => live.Released(last)).IfNone([]);
            Mount done = moved.Ran(Some(part.Owner), part.Released + released
                + ended.Track.Bind(static live => live.Lifted).Bind(lifted => Pointers.Received(map, pane, press.At, lifted, Some(part.Owner))).ToSeq());
            return press.Dragged.IsSome ? done : done.Picked(map, part.Owner);
        }

        Mount Exited(Mount next)
            => (from live in next.Pointers.Interaction
                from lifted in live.Track.Lifted
                where Pointers.Aimed(map, pane, press.At).IsNone
                let preview = Pointers.Previewed(map, live).Map(view => next.Laid.Painted(pane, view, now))
                select (next with { Pointers = next.Pointers with { Capture = None } }).WithEffects(live.Released + live.Track.Released(press with { Tree = part.Owner.Head.Bind(map.Presented) }))
                    .Lifting(lifted.Map(HostRequest (transfer) => new HostRequest.Drag(pane, transfer, press.At) { Preview = preview }))).IfNone(next);
    }
}
