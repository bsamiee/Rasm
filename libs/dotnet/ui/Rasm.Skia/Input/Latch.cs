using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record Latch {
    internal sealed record Tracking(Seq<Key> Owner, Option<(Gesture Gesture, Track Track)> Active) : Latch(Owner);

    internal sealed record Scroll(Seq<Key> Owner) : Latch(Owner) {
        internal bool Active { get; init; }
    }

    internal Seq<Key> Owner { get; }

    private Latch(Seq<Key> owner) => Owner = owner;

    internal bool Live
        => this switch {
            Tracking { Active.IsSome: var live } => live,
            Scroll scroll => scroll.Active,
        };

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Tracking { Active: var active } => active.Map(static live => live.Track.Cancelled()).IfNone([]),
            Scroll => [],
        };

    internal Latch Rested
        => this switch {
            Tracking tracking => tracking with { Active = None },
            Scroll scroll => scroll with { Active = false },
        };

    internal bool Owned(HitMap map)
        => Owner.Head.Exists(pane => !map.Inert(pane)) && this switch {
            Tracking tracking => map.EnabledInteractionAt(tracking.Owner).IsSome,
            Scroll scroll => map.ScrollerAt(scroll.Owner).IsSome,
        };

    internal static Mount Received(Mount mount, Key pane, EditPhase phase, SKPoint at, Gesture input, NodaTime.Duration now) {
        Option<SKPoint> valid = InputCoordinates.OptionalFinite(at);
        Gesture increment = input with { Convention = mount.Theme.Host.Modifiers };
        return (valid.IsNone && (phase == EditPhase.Begin || phase == EditPhase.Step) && mount.Pointers.Capture.IsNone) switch {
            true => mount.Remodified(increment.Modifiers),
            false => Dispatch(valid.Match(Some: point => mount.Pointed(pane, Some(point), increment.Modifiers), None: () => mount.Remodified(increment.Modifiers)), valid.IfNone(SKPoint.Empty)),
        };

        Mount Dispatch(Mount pointed, SKPoint position) {
            Mount next = pointed with { Pointers = pointed.Pointers with { Coasts = [] } };
            return next.Pointers.Capture.Match(
                Some: capture => capture switch {
                    PointerCapture.Tracking tracking when phase != EditPhase.Cancel => increment.Scrolling
                        .Map(scroll => (tracking with { Press = tracking.Press with { Scrolled = tracking.Press.Scrolled + scroll.DeviceDelta } }).Tracked(next))
                        .IfNone(next.Handled),
                    PointerCapture.Tracking or PointerCapture.Handle or PointerCapture.Pane => next,
                },
                None: () => phase.Switch(
                    (Mount: next, Pane: pane, At: position, Gesture: increment, Now: now),
                    begin: static held => Started(held.Mount, held.Pane, held.At, held.Gesture, EditPhase.Begin, held.Now),
                    preview: static held => Continued(held.Mount with { Pointers = held.Mount.Pointers with { Flung = None } }, held.Gesture, EditPhase.Preview),
                    step: static held => held.Mount.Pointers.Latch.Exists(static latch => latch is Tracking { Active.IsSome: true })
                        ? Continued(held.Mount, held.Gesture, EditPhase.Preview)
                        : Started(held.Mount, held.Pane, held.At, held.Gesture, EditPhase.Step, held.Now),
                    commit: static held => {
                        Mount done = Continued(held.Mount, held.Gesture, EditPhase.Commit);
                        return done with { Pointers = done.Pointers.Coasting(done.Laid.Trees, held.Now) };
                    },
                    cancel: static held => held.Mount.Routed(held.Mount.Pointers.Unlatched)));
        }
    }

    private static Mount Started(Mount mount, Key pane, SKPoint at, Gesture gesture, EditPhase phase, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        Seq<Seq<Key>> hits = map.Hit(pane, at).Strict();
        Mount ready = phase == EditPhase.Begin ? mount.Routed((mount.Pointers with { Flung = None }).Unlatched) : mount;
        Seq<(InteractionOwner Owner, Seq<Key> Hit)> chain = map.Chain(hits);
        return ready.Pointers.Latch.Filter(_ => phase == EditPhase.Begin).Bind(latch => latch switch {
            Tracking tracking => map.EnabledInteractionAt(tracking.Owner).Bind(owner => Offered(owner, hits.Find(hit => hit.StartsWith(owner.Path)).IfNone(owner.Path))),
            Scroll scroll => gesture.Scrolling.Bind(delta => Scrolled(delta, map.ScrollerAt(scroll.Owner).ToSeq())),
        }).IfNone(() => (gesture.Modifiers.HasFlag(KeyModifiers.Primary)
            || chain.Head.Exists(link => ready.Keys.Focused.Bind(map.Owner).Exists(owner => owner.Path == link.Owner.Path))
            ? Parts() || Scrollers()
            : Scrollers() || Parts()).IfNone(() => phase == EditPhase.Step ? ready : ready with { Pointers = ready.Pointers with { Latch = None } }));

        Option<Mount> Offered(InteractionOwner owner, Seq<Key> over)
            => phase == EditPhase.Step
                ? ready.Performed(map, owner, over, gesture)
                : from paneKey in owner.Path.Head
                  from tree in map.Presented(paneKey)
                  from reply in owner.Interaction.Began(gesture, new HitTarget(tree, owner, over))
                  select (ready with { Pointers = ready.Pointers with { Latch = new Tracking(owner.Path, reply.Track.Map(live => (gesture, live))) } }).Replied(reply);

        Option<Mount> Parts() => chain.Choose(link => Offered(link.Owner, link.Hit)).Head;

        Option<Mount> Scrollers() => gesture.Scrolling.Bind(scroll => Scrolled(scroll, map.Scrollers(pane, scroll.At)));

        Option<Mount> Scrolled(Gesture.Scroll scroll, Seq<Scroller> scrollers) {
            Seq<(Scroller Scroller, float Distance)> candidates = toSeq(from scroller in scrollers.AsEnumerable()
                                                                        let move = scroller.Movement(scroll)
                                                                        where move.Eligible
                                                                        orderby scroll.Precise && scroller.Axis != scroll.Along
                                                                        select (scroller, move.Distance));
            return candidates.Choose(candidate =>
                from tree in map.Tree(candidate.Scroller.Owner)
                let moved = ready.Changed(tree.Adjust(candidate.Scroller.Owner, value => value - candidate.Distance))
                where !ReferenceEquals(moved, ready)
                select moved with {
                    Pointers = phase == EditPhase.Step
                        ? moved.Pointers.Flinging(candidate.Scroller, -candidate.Distance, now)
                        : moved.Pointers with { Latch = new Scroll(candidate.Scroller.Owner) { Active = true } },
                }).Head || candidates.Head.Filter(_ => phase == EditPhase.Step).Map(_ => ready.Handled);
        }
    }

    private static Mount Continued(Mount mount, Gesture increment, EditPhase phase)
        => mount.Pointers.Latch.Bind(latch => latch switch {
            Tracking tracking => from live in tracking.Active
                                 from next in live.Gesture.Accumulated(increment)
                                 let aimed = next with { Tree = tracking.Owner.Head.Bind(mount.Laid.Map.Presented) }
                                 let reply = phase == EditPhase.Commit ? new Reply(live.Track.Released(aimed), None) : live.Track.Moved(aimed)
                                 select (mount with { Pointers = mount.Pointers with { Latch = new Tracking(tracking.Owner, reply.Track.Map(active => (next, active))) } }).Replied(reply),
            Scroll scroll => from slid in increment.Scrolling
                             where scroll.Active
                             from tree in mount.Laid.Map.Tree(scroll.Owner)
                             from scroller in tree.ScrollerAt(scroll.Owner)
                             let shifted = mount.Changed(tree.Adjust(scroll.Owner, value => value - scroller.Movement(slid).Distance))
                             select shifted with { Pointers = shifted.Pointers with { Latch = scroll with { Active = phase != EditPhase.Commit } } },
        }).IfNone(mount);
}
