using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record Latch(Seq<Key> Owner) {
    internal sealed record Tracking(Seq<Key> Owner, Type Kind, Gesture Input, Option<Track> Active) : Latch(Owner);

    internal sealed record Scroll(Seq<Key> Owner) : Latch(Owner) {
        internal bool Active { get; init; }
    }

    internal bool Live
        => this switch {
            Tracking { Active.IsSome: var live } => live,
            Scroll scroll => scroll.Active,
        };

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Tracking { Active: var active } => active.Map(static live => live.Cancelled()).IfNone([]),
            Scroll => [],
        };

    internal bool Owned(HitMap map)
        => Owner.Head.Exists(pane => !map.Inert(pane)) && this switch {
            Tracking tracking => map.EnabledInteractionAt(Owner).Exists(owner => owner.Interaction.GetType() == tracking.Kind),
            Scroll => map.ScrollerAt(Owner).IsSome,
        };

    private bool Follows(Gesture input)
        => this switch {
            Tracking tracking => tracking.Input.GetType() == input.GetType(),
            Scroll => input is Gesture.Scroll,
        };

    internal static Mount Received(Mount mount, Key pane, EditPhase phase, SKPoint at, Gesture input, NodaTime.Duration now) {
        Option<SKPoint> valid = InputCoordinates.OptionalFinite(at);
        Gesture increment = input with { Convention = mount.Theme.Host.Modifiers };
        bool resumes = phase == EditPhase.Begin && increment is Gesture.Scroll { Coasting: true };
        return ((valid.IsNone && (phase == EditPhase.Begin || phase == EditPhase.Step) && mount.Pointers.Capture.IsNone)
            || (resumes && !mount.Pointers.Latch.Exists(latch => latch.Follows(increment)))) switch {
                true => mount.Remodified(increment.Modifiers),
                false => Dispatch(valid.Match(Some: point => mount.Pointed(pane, Some(point), increment.Modifiers), None: () => mount.Remodified(increment.Modifiers)), valid.IfNone(SKPoint.Empty)),
            };

        Mount Dispatch(Mount pointed, SKPoint position) {
            Mount next = pointed with {
                Pointers = pointed.Pointers with {
                    Latch = resumes ? mount.Pointers.Latch : pointed.Pointers.Latch,
                    Coasts = [],
                    Flung = increment is Gesture.Scroll { Coasting: false } && phase != EditPhase.Preview ? pointed.Pointers.Flung : None,
                },
            };
            return next.Pointers.Capture.Match(
                Some: capture => capture switch {
                    PointerCapture.Tracking tracking when phase != EditPhase.Cancel => increment.Scrolling.Filter(static scroll => !scroll.Coasting)
                        .Map(scroll => (tracking with { Press = tracking.Press with { Scrolled = InputCoordinates.Added(tracking.Press.Scrolled, scroll.DeviceDelta) } }).Tracked(next))
                        .IfNone(next.Handled),
                    PointerCapture.Tracking or PointerCapture.Handle or PointerCapture.Pane => next,
                },
                None: () => phase.Switch(
                    (Mount: next, Pane: pane, At: position, Gesture: increment, Now: now),
                    begin: static held => Started(held.Mount, held.Pane, held.At, held.Gesture, EditPhase.Begin, held.Now),
                    preview: static held => Continued(held.Mount, held.Gesture, EditPhase.Preview, held.Now),
                    step: static held => held.Mount.Pointers.Latch.Exists(latch => latch.Live && latch.Follows(held.Gesture))
                        ? Continued(held.Mount, held.Gesture, EditPhase.Step, held.Now)
                        : Started(held.Mount, held.Pane, held.At, held.Gesture, EditPhase.Step, held.Now),
                    commit: static held => {
                        Mount done = Continued(held.Mount, held.Gesture, EditPhase.Commit, held.Now);
                        return done.Pointers.Flung.IsSome ? done with { Pointers = done.Pointers.Coasting(done.Laid.Trees, held.Now) } : done;
                    },
                    cancel: static held => held.Mount.Pointers.Latch.ForAll(latch => latch.Follows(held.Gesture))
                        ? held.Mount.Routed(held.Mount.Pointers.Unlatched) : held.Mount));
        }
    }

    private static Mount Started(Mount mount, Key pane, SKPoint at, Gesture gesture, EditPhase phase, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        Seq<Seq<Key>> hits = map.Hit(pane, at).Strict();
        Mount ready = phase == EditPhase.Begin ? mount.Routed(mount.Pointers.Unlatched) : mount;
        Seq<(InteractionOwner Owner, Seq<Key> Hit)> chain = map.Chain(hits);
        return (gesture is Gesture.Scroll { Coasting: true }
            ? mount.Pointers.Latch.Bind(latch => latch switch {
                Tracking tracking => map.EnabledInteractionAt(tracking.Owner).Bind(owner => Offered(owner, hits.Find(hit => hit.StartsWith(owner.Path)).IfNone(owner.Path))),
                Scroll scroll => Continued(ready with { Pointers = ready.Pointers with { Latch = scroll with { Active = true } } }, gesture, EditPhase.Preview, now),
            })
            : gesture.Convention.IsCommand(gesture.Modifiers) || chain.Head.Exists(link => ready.Keys.Focused.Bind(map.Owner).Exists(owner => owner.Path == link.Owner.Path))
                ? Parts() || Scrollers()
                : Scrollers() || Parts()).IfNone(ready);

        Option<Mount> Offered(InteractionOwner owner, Seq<Key> over)
            => phase == EditPhase.Step
                ? ready.Performed(map, owner, over, gesture)
                : from paneKey in owner.Path.Head
                  from tree in map.Presented(paneKey)
                  from reply in owner.Interaction.Began(gesture, new HitTarget(tree, owner, over))
                  select (ready with { Pointers = ready.Pointers with { Latch = new Tracking(owner.Path, owner.Interaction.GetType(), gesture, reply.Track) } }).Replied(reply);

        Option<Mount> Parts() => chain.Choose(link => Offered(link.Owner, link.Hit)).Head;
        Option<Mount> Scrollers() => gesture.Scrolling.Bind(Scrolled);

        Option<Mount> Scrolled(Gesture.Scroll scroll) {
            Seq<(Scroller Scroller, float Distance)> candidates = toSeq(from scroller in map.Scrollers(pane, scroll.At).AsEnumerable()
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

    private static Mount Continued(Mount mount, Gesture increment, EditPhase phase, NodaTime.Duration now)
        => mount.Pointers.Latch.Bind(latch => latch switch {
            Tracking tracking => from live in tracking.Active
                                 from next in tracking.Input.Accumulated(increment)
                                 let aimed = next with { Tree = tracking.Owner.Head.Bind(mount.Laid.Map.Presented) }
                                 let reply = phase == EditPhase.Commit ? new Reply(live.Released(aimed)) : live.Moved(aimed)
                                 select (mount with { Pointers = mount.Pointers with { Latch = tracking with { Input = next, Active = reply.Track } } }).Replied(reply),
            Scroll scroll => from slid in increment.Scrolling
                             where scroll.Active
                             from tree in mount.Laid.Map.Tree(scroll.Owner)
                             from scroller in tree.ScrollerAt(scroll.Owner)
                             let distance = -scroller.Movement(slid).Distance
                             let shifted = mount.Changed(tree.Adjust(scroll.Owner, value => value + distance))
                             select shifted.Handled with {
                                 Pointers = phase == EditPhase.Step ? shifted.Pointers.Flinging(scroller, distance, now)
                                     : shifted.Pointers with { Latch = scroll with { Active = phase != EditPhase.Commit } },
                             },
        }).IfNone(mount);
}
