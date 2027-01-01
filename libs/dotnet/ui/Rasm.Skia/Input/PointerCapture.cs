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

internal closed record PointerCapture(Seq<Key> Owner, Seq<Key> Hit) {
    internal sealed record Tracking(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit) {
        internal bool Opened { get; init; }
        internal bool Rested { get; init; }
        internal Seq<IO<Unit>> Released { get; init; }
        internal Option<Type> Kind { get; init; }
        internal Option<Interaction.Select> Flow { get; init; }
        internal Option<TextSession> Entering { get; init; }
        internal Option<(Seq<Key> Keys, Lift Source)> Lifted => !Opened && Press.Dragged.IsSome ? Track.Lifted : None;

        internal bool Current(Option<TextSession> entering)
            => Entering.ForAll(text => entering.Exists(session => session.Pane == text.Pane && session.Matches(Some(text.Field), Some(text.Revision))));

        internal bool Owns(HitMap map, Option<TextSession> entering)
            => Current(entering) && Flow.Match(
                Some: flow => Owner.Head.Bind(map.Presented).Exists(flow.HasVisibleSlice),
                None: () => Kind.Match(
                    Some: kind => map.EnabledInteractionAt(Owner).Exists(owner => owner.Interaction.GetType() == kind),
                    None: () => map.Lifting(Owner).Exists(lifting => lifting.Layout.Path == Owner)));

        internal Mount Tracked(Mount mount) {
            Reply reply = Track.Moved(Press with { Tree = Owner.Head.Bind(mount.Laid.Map.Presented) });
            Option<PointerCapture> capture = reply.Track.Map<PointerCapture>(live => this with { Track = live, Entering = reply.Entering || Entering });
            return (mount with { Pointers = mount.Pointers with { Capture = capture } })
                .Replied(reply.Track.IsSome ? reply : reply with { Effects = reply.Effects + Released });
        }
    }

    internal sealed record Handle(Seq<Key> Owner, SKPoint From, float Start) : PointerCapture(Owner, Owner);

    internal sealed record Pane(Seq<Key> Owner, SKPoint From, PaneFrame Start, Option<UnitPoint> Edge) : PointerCapture(Owner, Owner) {
        internal SKRect Frame { get; init; } = Start.Frame;

        internal UnitPoint At => new(Share(Frame.Left - Start.Room.Left, Start.Room.Width - Frame.Width), Share(Frame.Top - Start.Room.Top, Start.Room.Height - Frame.Height));
        internal Option<float> Width => Edge.Map(_ => Frame.Width);
        internal CursorShape Cursor => Edge.Match(Some: static _ => CursorShape.Resizing(PhysicalAxis.Horizontal), None: static () => CursorShape.Move);

        internal Option<(float X, float Y)> Window(Stage stage)
            => (Edge.IsSome ? Start.Plane == PanePlane.Window
                : !stage.Regions.IsEmpty && !stage.Regions.Exists(region => region.Frame.Contains(From + (Frame.Location - Start.Frame.Location))))
                ? Some((Frame.Left - Start.Room.Left, Frame.Top - Start.Room.Top)) : None;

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

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Tracking tracking => tracking.Released + tracking.Track.Cancelled(),
            Handle or Pane => [],
        };

    internal bool Owned(HitMap map, Option<TextSession> entering)
        => Owner.Head.Exists(pane => !map.Inert(pane)) && this switch {
            Tracking tracking => tracking.Owns(map, entering),
            Handle handle => map.ScrollerAt(handle.Owner).IsSome,
            Pane grip => grip.Owner.Head.Exists(pane => map.Frame(pane).IsSome),
        };

    // --- [CAPTURE]

    internal static Mount Began(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        SKPoint at = pointer.At;
        Mount dismissed = (mount with { Pointers = mount.Pointers.Dismissed }).Cancel();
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
        bool primary = pointer.Button == PointerButton.Primary;
        Option<(PaneFrame Frame, PaneTree Tree)> movable = mount.Laid.Movable(pane).Filter(_ => primary);
        Option<(Mount Next, bool Opens)> lifted = from over in hits.Head.Filter(_ => primary)
                                                  from lifting in map.Lifting(over)
                                                  let track = new Track { Lifted = Some((lifting.Layout.Path.Last.ToSeq(), lifting.Lift)) }
                                                  select (Next: Captured(new Tracking(lifting.Layout.Path, over, Pressing(mount, pointer), track)), Opens: lifting.Opens.IsSome);
        return (movable.Bind(held => Pointers.Edge(held.Frame, held.Tree, at).Map(edge => Grabbed(held.Frame, Some(edge))))
            || (from top in hits.Head
                from scroller in Pointers.Thumb(map, top)
                select Captured(new Handle(top, at, scroller.Thumb)))
            || lifted.Filter(static held => held.Opens).Map(static held => held.Next)
            || mount.Chained(map, map.Chain(hits), hits.Head, InputAction.Press, Pointers.Staged(map, pane, at), (owner, over) => Pressed(mount, owner, over, pointer, now))
            || (from over in hits.Head
                from field in map.Node(over).Filter(static layout => layout.View.Style.Role.Exists(static role => role.Is(StyleRole.Field)))
                from entry in field.Preorder.Choose(layout => map.EnabledInteractionAt(layout.Path))
                    .Find(static owner => owner.Interaction is Interaction.Enter or Interaction.Select)
                from pressed in Pressed(mount, entry, entry.Path, pointer, now)
                select pressed)
            || lifted.Map(static held => held.Next)
            || movable.Map(held => Grabbed(held.Frame, None))).IfNone(mount);

        Mount Captured(PointerCapture capture) => (mount with { Pointers = mount.Pointers with { Capture = capture } }).Handled;
        Mount Grabbed(PaneFrame frame, Option<UnitPoint> edge) => Captured(new Pane(Seq(pane), frame.Frame.Location + at, frame, edge));
    }

    private static Gesture.Press Pressing(Mount mount, InputEvent.Pointer pointer)
        => new(pointer.At, None, pointer.Button, pointer.Clicks) { Convention = mount.Theme.Host.Modifiers, Modifiers = pointer.Modifiers, RecordsTrail = false };

    private static Option<Mount> Pressed(Mount mount, InteractionOwner owner, Seq<Key> over, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        Mount focused = mount with { Keys = mount.Keys.Refocused(Routing.Element(map, owner.Path, over)) };
        return owner.Interaction switch {
            Interaction.Browse browse => focused.Browsing(owner, browse),
            Interaction.Press or Interaction.Choose or Interaction.Drag or Interaction.Navigate
                or Interaction.Trace or Interaction.Select or Interaction.Enter or Interaction.Chord
                => from tree in owner.Path.Head.Bind(map.Presented)
                   let trail = owner.Interaction.RecordsTrail
                   let press = Pressing(mount, pointer) with {
                       RecordsTrail = trail,
                       Trail = trail ? [new PointerPoint(pointer.At, now) { Stylus = pointer.Stylus }] : [],
                   }
                   let aim = new HitTarget(tree, owner, over, mount.Keys.Editing(owner.Path))
                   let held = owner.Interaction is Interaction.Press button ? button.Held : Option<Func<bool, IO<Unit>>>.None
                   from reply in owner.Interaction.Began(press, aim)
                   select (focused with {
                       Pointers = focused.Pointers with {
                           Capture = reply.Track.Map<PointerCapture>(live => new Tracking(owner.Path, over, press, live) {
                               Entering = reply.Entering,
                               Released = held.Map(run => run(false)).ToSeq(),
                               Kind = owner.Interaction.GetType(),
                               Flow = owner.Interaction is Interaction.Select flow && owner.Layout.TextNode.Exists(text => flow.Includes(text.Written.Content))
                                   && flow.HasVisibleSlice(tree) ? Some(flow) : None,
                           }),
                       },
                   }).Replied(reply with { Effects = held.Map(run => run(true)).ToSeq() + reply.Effects }),
        };
    }

    // --- [MOVEMENT]

    internal static Mount Moved(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        Mount pointed = pointer.Location.Match(Some: at => mount.Pointed(pane, Some(at), pointer.Modifiers), None: () => mount.Remodified(pointer.Modifiers));
        Mount held = pointer.Phase == EditPhase.Commit ? pointed with { Pointers = pointed.Pointers with { Capture = None } } : pointed;
        return pointed.Pointers.Capture.Map(capture => capture switch {
            Tracking tracking => Dragged(held, pane, tracking, pointer, now),
            Handle handle => (from at in pointer.Location
                              from tree in handle.Owner.Head.Bind(held.Laid.Trees.Find)
                              from scroller in tree.ScrollerAt(handle.Owner)
                              select held.Changed(tree.Adjust(scroller.Owner, value => scroller.ThumbRatio > 0f
                                  ? (handle.Start + scroller.Axis.Of(at - handle.From)) * scroller.ThumbRatio : value))).IfNone(held).Handled,
            Pane grip => Shifted(held, pane, grip, pointer, now),
        }).IfNone(pointed);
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
                     let window = moved.Window(laid.Stage)
                     let kept = content with {
                         Place = floating with { At = [moved.At], Window = window },
                         Width = moved.Width.Map(static width => (Sizing)new Sizing.Fixed(new StyleLength(width))).IfNone(content.Width),
                     }
                     let next = mount with { Laid = laid.Resized(kept) }
                     select next.Arranged(now).IfFail(next)
                         .WithEffects(content.Layout.Map(held => held.Edited(new Edit<SessionLayout>(EditPhase.Commit, layout => layout with {
                             Moved = layout.Moved.AddOrUpdate(key, moved.At),
                             Windows = window.Map(offset => layout.Windows.AddOrUpdate(key, offset)).IfNone(() => layout.Windows.Remove(key)),
                             Sized = moved.Width.Fold(layout.Sized, (sized, width) => sized.AddOrUpdate(key, width)),
                         }))).ToSeq())).IfNone(mount).Handled,
        };
    }

    private static Mount Dragged(Mount mount, Key pane, Tracking tracking, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        float slop = map.Node(tracking.Owner).Map(static layout => layout.Style[LengthProperty.Slop]).IfNone(0f);
        Gesture.Press press = tracking.Press.Updated(pointer.At, pointer.Stylus, slop, now) with { Modifiers = pointer.Modifiers, Ended = pointer.Phase == EditPhase.Commit };
        return press switch {
            { Ended: true } => Released(),
            var same when same == tracking.Press => mount.Handled,
            _ => Exited((tracking with { Press = press }).Tracked(mount)),
        };

        Mount Released() {
            Gesture.Press last = press with { Tree = tracking.Owner.Head.Bind(map.Presented) };
            Reply ended = !tracking.Opened && tracking.Entering.IsSome ? tracking.Track.Moved(last) : new Reply([], Some(tracking.Track));
            Mount moved = mount.Replied(ended, Some(tracking.Owner));
            Seq<IO<Unit>> released = tracking.Opened ? tracking.Track.Cancelled() : ended.Track.ToSeq().Bind(live => live.Released(last)
                + press.Dragged.Bind(at => live.Lifted.Bind(payload => Pointers.Received(map, pane, at, payload, tracking.Owner))).ToSeq());
            Mount done = moved.Ran(Some(tracking.Owner), tracking.Released + released);
            return press.Dragged.IsSome ? done : (from lifting in map.Lifting(tracking.Hit)
                                                  where !tracking.Opened && lifting.Layout.Path == tracking.Owner
                                                  from view in lifting.Opens
                                                  select done.Toggled(map, view, None)).IfNone(() => done.Picked(map, tracking.Owner));
        }

        Mount Exited(Mount next)
            => (from live in next.Pointers.Tracking
                from lifted in live.Lifted
                where Pointers.Aimed(map, pane, press.At).IsNone
                let preview = Pointers.Previewed(map, live).Map(view => next.Laid.Painted(pane, view, now))
                select (next with { Pointers = next.Pointers with { Capture = None } }).WithEffects(live.Released + live.Track.Released(press with { Tree = tracking.Owner.Head.Bind(map.Presented) }))
                    .Lifting(lifted.Source.Payload(lifted.Keys).Map(HostRequest (transfer) => new HostRequest.Drag(pane, transfer, press.At) {
                        Preview = preview, Outside = lifted.Source.Outside.Map(follow => follow(lifted.Keys)),
                    }))).IfNone(next);
    }
}
