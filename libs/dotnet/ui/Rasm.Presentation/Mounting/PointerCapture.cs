using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record PointerCapture {

    // --- [OWNERSHIP]

    private PointerCapture(Seq<Key> owner, Seq<Key> hit) => (Owner, Hit) = (owner, hit);

    internal Seq<Key> Owner { get; }
    internal Seq<Key> Hit { get; }

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Part part => part.Released + part.Track.Cancelled(),
            Handle or Pane => [],
        };

    internal bool Owned(HitMap map)
        => Owner.Head.Exists(pane => !map.Inert(pane)) && this switch {
            Part part => map.EnabledPartAt(part.Owner).IsSome,
            Handle handle => map.ScrollerAt(handle.Owner).IsSome,
            Pane grip => grip.Owner.Head.Exists(pane => map.Frame(pane).IsSome),
        };

    // --- [CASES]

    internal sealed record Part(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit) {
        internal bool Opened { get; init; }
        internal Seq<IO<Unit>> Released { get; init; }

        internal Mount Tracked(Mount mount) {
            Reply reply = Track.Moved(Press);
            return mount.Replied(reply.Track.IsSome ? reply : reply with { Effects = reply.Effects + Released },
                (held, track) => held with { Pointers = held.Pointers with { Capture = track.Map(live => (PointerCapture)(this with { Track = live })) } });
        }

        internal static Reply Began(Gesture.Press press, HitTarget aim, IO<Unit> activate)
            => new([], Some(new Track(_ => Began(press, aim, activate),
                gesture => gesture is Gesture.Press up && (up.At == press.From || up.Dragged.IsNone) && aim.Hits(up.At) ? [activate] : [],
                static () => [])));

        internal static Option<IO<Unit>> Activation(Gesture.Press press, HitTarget aim)
            => press.Clicks is not 2 ? None : aim.Owner.Part switch {
                Parts.Part.Press button => button.Activated.Map(run => run(aim.Owner.Bounds)),
                Parts.Part.Choose choose => from run in choose.Activated
                                            from tile in choose.Tiles(aim.Owner.Layout).Find(tile => aim.Hit.StartsWith(tile.Layout.Path))
                                            select run(tile.Key),
                Parts.Part.Drag drag => drag.Activated.Map(run => run(aim.Owner.Bounds)),
                Parts.Part.Navigate or Parts.Part.Trace or Parts.Part.Select or Parts.Part.Enter or Parts.Part.Chord or Parts.Part.Browse => None,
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

    // --- [CAPTURE]

    internal static Mount Began(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        SKPoint at = pointer.At;
        Mount dismissed = mount.Routed((mount.Pointers.Dismissed with { Coasts = [] }).Uncaptured);
        Seq<OpenedView> outside = mount.Laid.Openings.Layers(map).Filter(static held => held.Dismisses).Rev().TakeWhile(held => !(held.Pane == pane
            || ((held.Acts.IsEmpty || held.Acts.Exists(static act => act == Act.Press)) && map.Tree(held.Anchor)
                .Exists(tree => tree.Pane == pane && tree.Frame(held.Anchor).Exists(frame => frame.Contains(at)))))).Strict();
        Mount ready = outside.IsEmpty ? dismissed : dismissed.Closed(outside).Handled;
        return outside.Exists(static held => held.Opening.Tier == Tier.Modal) ? ready : Engaged(ready, pane, pointer, now);
    }

    private static Mount Engaged(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        SKPoint at = pointer.At;
        Seq<Seq<Key>> hits = map.Hit(pane, at);
        Gesture.Press press = new(at, None, pointer.Button, pointer.Clicks) {
            Modifiers = pointer.Modifiers,
            Trail = [new StrokePoint(new Vector2(at.X, at.Y), now) { Stylus = pointer.Stylus }],
        };
        Option<(PaneFrame Frame, PaneTree Tree)> movable = mount.Laid.Movable(pane).Filter(_ => pointer.Button == PointerButton.Primary);
        return (movable.Bind(held => Pointers.Edge(held.Frame, held.Tree, at).Map(edge => Grabbed(held.Frame, Some(edge))))
            || (from top in hits.Head
                from scroller in Pointers.Thumb(map, top)
                select (mount with { Pointers = mount.Pointers with { Capture = new Handle(top, at, scroller.Value) } }).Handled)
            || mount.Chained(map, map.Chain(hits), hits.Head, Act.Press, Pointers.Staged(map, pane, at), (owner, over) => Pressed(mount, owner, over, press))
            || movable.Map(held => Grabbed(held.Frame, None))).IfNone(mount);

        Mount Grabbed(PaneFrame frame, Option<UnitPoint> edge) => (mount with { Pointers = mount.Pointers with { Capture = new Pane(Seq(pane), frame.Frame.Location + at, frame, edge) } }).Handled;
    }

    private static Option<Mount> Pressed(Mount mount, PartOwner owner, Seq<Key> over, Gesture.Press press) {
        HitMap map = mount.Laid.Map;
        Mount focused = mount with { Keys = mount.Keys.Refocused(Mount.Element(map, owner.Path, over)) };
        return owner.Part switch {
            Parts.Part.Browse browse => owner.Path.Head.Map(pane =>
                focused.Requested(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            Parts.Part.Press or Parts.Part.Choose or Parts.Part.Drag or Parts.Part.Navigate or Parts.Part.Trace or Parts.Part.Select or Parts.Part.Enter or Parts.Part.Chord
                => from tree in owner.Path.Head.Bind(map.Presented)
                   let aim = new HitTarget(tree, owner, over)
                   let held = owner.Part is Parts.Part.Press button ? button.Held : Option<Func<bool, IO<Unit>>>.None
                   from reply in Part.Activation(press, aim).Map(run => Part.Began(press, aim, run)) || aim.Began(press)
                   select focused.Replied(reply with { Effects = held.Map(run => run(true)).ToSeq() + reply.Effects }, (next, track) => next with {
                       Pointers = next.Pointers with {
                           Capture = track.Map(live => (PointerCapture)new Part(owner.Path, over, press, live) {
                               Released = held.Map(run => run(false)).ToSeq(),
                           }),
                       },
                   }),
        };
    }

    // --- [MOVEMENT]

    internal Mount Moved(Mount mount, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        Mount held = pointer.Phase == EditPhase.Commit ? mount with { Pointers = mount.Pointers with { Capture = None } } : mount;
        return this switch {
            Part part => Dragged(held, pane, part, pointer, now),
            Handle handle => (from tree in handle.Owner.Head.Bind(held.Laid.Trees.Find)
                              from scroller in tree.ScrollerAt(handle.Owner)
                              select held.Changed(tree.Adjust(scroller.Owner, _ => handle.Start + scroller.ThumbRatio
                                  * scroller.Axis.Of(pointer.At - handle.From)))).IfNone(held).Handled,
            Pane grip => Shifted(held, pane, grip, pointer, now),
        };
    }

    private static Mount Shifted(Mount mount, Key pane, Pane grip, InputEvent.Pointer pointer, NodaTime.Duration now) {
        StageLayout laid = mount.Laid;
        Pane moved = Pointers.Staged(laid.Map, pane, pointer.At)
            .Map(at => grip.Dragged(at, grip.Owner.Head.Bind(laid.Trees.Find).Map(static tree => tree.Layout.Least.Value).IfNone(0f)))
            .IfNone(grip);
        return (pointer.Phase == EditPhase.Commit) switch {
            false => (mount with { Pointers = mount.Pointers with { Capture = moved } }).Arranged(now).IfFail(mount).Handled,
            true => (from key in moved.Owner.Head
                     from content in laid.Asked.Find(key)
                     from floating in Optional(content.Place as Place.Floating)
                     let kept = content with {
                         Place = floating with { At = moved.At },
                         Width = moved.Width.Map(static width => (Sizing)new Sizing.Fixed(new Metric.Points(width))).IfNone(content.Width),
                     }
                     select (mount with { Laid = laid with { Contents = laid.Contents.Map(held => held.Pane == key ? kept : held), Asked = laid.Asked.SetItem(key, kept) } })
                         .WithEffects([content.Relaid(layout => layout with {
                             Moved = layout.Moved.AddOrUpdate(key, moved.At),
                             Sized = moved.Width.Fold(layout.Sized, (sized, width) => sized.AddOrUpdate(key, width)),
                         })])).IfNone(mount).Handled,
        };
    }

    private static Mount Dragged(Mount mount, Key pane, Part part, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        float slop = map.Node(part.Owner).Map(static layout => layout.Style[StyleLength.Slop]).IfNone(0f);
        Gesture.Press press = part.Press.Updated(pointer.At, pointer.Stylus, slop, now) with { Modifiers = pointer.Modifiers, Ended = pointer.Phase == EditPhase.Commit };
        return press switch {
            { Ended: true } => Released(),
            var same when same == part.Press => mount.Handled,
            _ => Exited((part with { Press = press }).Tracked(mount)),
        };

        Mount Released() {
            Mount done = mount.Ran(Some(part.Owner), (part.Opened ? part.Cancelled : part.Released + part.Track.Released(press))
                + part.Track.Lifted.Bind(lifted => Pointers.Received(map, pane, press.At, lifted, Some(part.Owner))).ToSeq()).Handled;
            return press.Dragged.IsSome ? done : done.Closed(done.Laid.Openings.Picked(map, part.Owner));
        }

        Mount Exited(Mount next)
            => (from live in next.Pointers.Part
                from lifted in live.Track.Lifted
                where Pointers.Aimed(map, pane, press.At).IsNone
                let preview = Pointers.Previewed(map, live).Map(view => next.Laid.Painted(pane, view, now))
                select (next with { Pointers = next.Pointers with { Capture = None } }).WithEffects(live.Released + live.Track.Released(press))
                    .Lifting(lifted.Map(PaneChange (transfer) => new PaneChange.Lifted(pane, transfer, press.At) { Preview = preview }))).IfNone(next);
    }
}
