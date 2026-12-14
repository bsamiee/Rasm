using System.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Streams {
    extension(Mount mount) {

        // --- [PHASES]

        internal Mount Streamed(InputEvent input, SKPoint at, Edit<Gesture> edit)
            => mount.Pointed(at, input.Modifiers).Then(next => next.Streamed(at, edit.Map(gesture => gesture with { Modifiers = input.Modifiers }).As()));

        internal Mount Unlatched()
            => mount.Routing.Latch.Map(latch => (mount with {
                Routing = mount.Routing with { Latch = latch.Switch(part: static part => (Latch)(part with { Active = None }), scroll: static scroll => scroll with { Active = None }) },
            }).WithEffects(latch.Cancelled)).IfNone(mount);

        private Mount Streamed(SKPoint at, Edit<Gesture> edit)
            => mount.Routing.Capture.Match(
                Some: capture => (from increment in edit.Value
                                  where edit.Phase != EditPhase.Cancel
                                  from turned in mount.Turned(capture, increment)
                                  select turned).IfNone(mount),
                None: () => edit.Value.Match(
                    Some: increment => edit.Phase.Switch(
                        (Mount: mount, At: at, Increment: increment),
                        begin: static held => held.Mount.Unlatched().Then(next => next.Latching(next.Scene.Hit(held.At), held.Increment)),
                        preview: static held => held.Mount.Continued(held.Increment, static (live, next) => live.Track.Moved(next), static scroll => Some(scroll)),
                        step: static held => held.Mount.Prioritized(held.Mount.Scene.Hit(held.At), held.Increment,
                            (owner, over) => held.Mount.Performed(owner, over, held.Increment),
                            (scroll, scrollers) => Some(held.Mount.Slid(scrollers, scroll).Map(static slid => slid.Moved).IfNone(held.Mount.Handled))).IfNone(held.Mount),
                        commit: static held => held.Mount.Continued(held.Increment, static (live, next) => new Reply(live.Track.Released(next), None), static _ => None),
                        cancel: static held => held.Mount.Unlatched()),
                    None: () => mount.Unlatched()));

        private Option<Mount> Turned(PointerCapture capture, Gesture increment)
            => capture.Switch(
                (Mount: mount, Increment: increment),
                part: static (held, part) => Some(held.Increment.Scrolling.Map(scroll => part.Press with { Scrolled = part.Press.Scrolled + scroll.Delta })
                    .Map(press => held.Mount.Tracked(part with { Press = press }, part.Track.Moved(press))).IfNone(held.Mount.Handled)),
                handle: static (_, _) => None);

        // --- [LATCHES]

        private Mount Latching(Seq<Seq<Key>> hits, Gesture increment)
            => (mount.Routing.Latch.Bind(latch => latch.Switch(
                    (Mount: mount, Hits: hits, Increment: increment),
                    part: static (held, part) => held.Mount.Scene.EnabledPartAt(part.Owner).Bind(owner => held.Mount.Opened(owner, held.Hits.Find(hit => hit.StartsWith(owner.Path)).IfNone(owner.Path), held.Increment)),
                    scroll: static (held, scroll) => from slid in held.Increment.Scrolling
                                                     from scroller in held.Mount.Scene.ScrollerAt(scroll.Owner)
                                                     where scroller.Scrolls(slid.Delta)
                                                     from latched in held.Mount.Latched([scroller], slid)
                                                     select latched))
                || mount.Prioritized(hits, increment, (owner, over) => mount.Opened(owner, over, increment), (scroll, scrollers) => mount.Latched(scrollers, scroll)))
                .IfNone(mount with { Routing = mount.Routing with { Latch = None } });

        private Option<Mount> Prioritized(Seq<Seq<Key>> hits, Gesture gesture, Func<PartOwner, Seq<Key>, Option<Mount>> part, Func<Gesture.Scroll, Seq<Scroller>, Option<Mount>> core) {
            Seq<(PartOwner Owner, Seq<Key> Hit)> chain = mount.Scene.Chain(hits);
            Option<Seq<Key>> holding = mount.Focused.Bind(mount.Scene.Owner).Map(static owner => owner.Path);
            return gesture.Modifiers.Primary || chain.Head.Exists(link => holding == Some(link.Owner.Path)) ? Parts() || Scrollers() : Scrollers() || Parts();

            Option<Mount> Parts() => chain.Choose(link => part(link.Owner, link.Hit)).Head;

            Option<Mount> Scrollers()
                => from scroll in gesture.Scrolling
                   let scrollers = mount.Scene.Scrollers(hits, scroll.Delta)
                   where !scrollers.IsEmpty
                   from moved in core(scroll, scrollers)
                   select moved;
        }

        private Option<Mount> Opened(PartOwner owner, Seq<Key> over, Gesture increment)
            => owner.Part.Began(increment, new HitTarget(mount.Scene, owner, over)).Map(reply => mount.Replied(reply, track => mount.Routing with { Latch = new Latch.Part(owner.Path, track.Map(held => (increment, held))) }));

        private Option<Mount> Latched(Seq<Scroller> scrollers, Gesture.Scroll scroll)
            => mount.Slid(scrollers, scroll).Map(held => held.Moved with { Routing = held.Moved.Routing with { Latch = new Latch.Scroll(held.Owner, Some(scroll)) } });

        private Option<(Seq<Key> Owner, Mount Moved)> Slid(Seq<Scroller> scrollers, Gesture.Scroll scroll)
            => scrollers.Map(scroller => (scroller.Owner, Moved: mount.Slid(scroller, scroll.Delta))).Find(held => !ReferenceEquals(held.Moved, mount));

        private Mount Slid(Scroller scroller, Vector2 delta) => mount.Changed(mount.Scene.Adjust(scroller.Owner, value => value - scroller.Axis.Of(delta)));

        private Mount Continued(Gesture increment, Func<(Gesture Gesture, Track Track), Gesture, Reply> step, Func<Gesture.Scroll, Option<Gesture.Scroll>> kept)
            => mount.Routing.Latch.Bind(latch => latch.Switch(
                (Mount: mount, Increment: increment, Step: step, Kept: kept),
                part: static (held, part) => from live in part.Active
                                             from next in live.Gesture.Accumulated(held.Increment)
                                             select held.Mount.Replied(held.Step(live, next), track => held.Mount.Routing with { Latch = new Latch.Part(part.Owner, track.Map(moved => (next, moved))) }),
                scroll: static (held, scroll) => from live in scroll.Active
                                                 from slid in held.Increment.Scrolling
                                                 from scroller in held.Mount.Scene.ScrollerAt(scroll.Owner)
                                                 select held.Mount.Slid(scroller, slid.Delta) with { Routing = held.Mount.Routing with { Latch = scroll with { Active = held.Kept(slid with { Delta = live.Delta + slid.Delta }) } } }))
                .IfNone(mount);
    }
}
