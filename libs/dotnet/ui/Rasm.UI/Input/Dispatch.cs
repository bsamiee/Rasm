using Rasm.UI.Automation;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Dispatch {
    extension(Mount mount) {

        // --- [DISPATCH]

        internal Mount Dispatched(InputEvent input)
            => input.Switch(
                mount.Unhandled,
                pointer: static (held, pointer) => pointer.Stroke.Value.Match(
                    Some: sample => held.Pointed(sample.At, pointer.Modifiers).Then(next => next.Stroked(sample, pointer)),
                    None: () => held.Cancel()),
                hover: static (held, hover) => held.Pointed(hover.At, hover.Modifiers),
                scroll: static (held, scroll) => held.Streamed(scroll, scroll.At, scroll.Delta.Map(delta => (Gesture)new Gesture.Scroll(scroll.At, delta)).As()),
                magnify: static (held, magnify) => held.Streamed(magnify, magnify.At, magnify.Amount.Map(amount => (Gesture)new Gesture.Magnify(magnify.At, amount)).As()),
                rotate: static (held, rotate) => held.Streamed(rotate, rotate.At, rotate.Radians.Map(radians => (Gesture)new Gesture.Rotate(rotate.At, radians)).As()),
                drop: static (held, drop) => held.Pointed(drop.At, drop.Modifiers).Then(next => next.Dropped(drop)),
                perform: static (held, perform) => perform.Act == Act.Cancel && held.Routing.Capture.IsSome ? held.Uncaptured() : held.Targeted(perform).IfNone(held));

        internal Mount Cancel() => mount.Uncaptured().Then(static next => next.Unlatched());

        internal Mount Pointed(Option<SKPoint> at, KeyModifiers modifiers)
            => mount with {
                Routing = mount.Routing with {
                    Pointer = at,
                    Modifiers = modifiers,
                    Latch = at == mount.Routing.Pointer ? mount.Routing.Latch : mount.Routing.Latch.Filter(static latch => latch.Switch(part: static part => part.Active.IsSome, scroll: static scroll => scroll.Active.IsSome)),
                },
            };

        // --- [STEPS]

        internal Mount Changed(SceneChange next) => ReferenceEquals(next.Scene, mount.Scene) ? mount : mount.Applied(next).Handled;

        internal Mount Replied(Reply reply, Func<Option<Track>, Routing> routed) => (mount with { Routing = routed(reply.Track) }).WithEffects(reply.Effects).Handled;

        internal Option<Mount> Performed(PartOwner owner, Seq<Key> over, Gesture gesture)
            => owner.Part.Performed(gesture, new HitTarget(mount.Scene, owner, over))
                .Map(reply => mount.WithEffects(reply.Effects).Handled.Then(next => gesture is Gesture.Perform { Act.Activates: true } ? next.Picked(owner.Path) : next));

        internal Option<Mount> Chained(Seq<(PartOwner Owner, Seq<Key> Hit)> chain, Option<Seq<Key>> over, Act act, Option<SKPoint> at, Func<PartOwner, Seq<Key>, Option<Mount>> ask)
            => (from target in over
                from anchored in (from prefix in target.Inits.Rev()
                                  where mount.Scene.Index.Find(prefix).Exists(static layout => !layout.Style.States.Contains(StyleState.Disabled))
                                  from held in mount.Scene.Anchoring(prefix)
                                  where held.Acts.Exists(opens => opens == act)
                                  select (Layer: held, Depth: prefix.Count)).Head
                select anchored).Match(
                Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth).Choose(link => ask(link.Owner, link.Hit)).Head || Some(mount.Toggled(anchored.Layer, at)),
                None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
    }
}
