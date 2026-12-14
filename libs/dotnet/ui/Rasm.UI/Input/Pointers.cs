using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Pointers {
    extension(Mount mount) {

        // --- [STROKES]

        internal Mount Stroked(PointerSample sample, InputEvent.Pointer pointer)
            => pointer.Stroke.Phase.Switch(
                (Mount: mount, Sample: sample, Pointer: pointer),
                begin: static held => held.Mount.Uncaptured().Then(next => next.Pressed(held.Sample, held.Pointer)),
                preview: static held => held.Mount.Moved(held.Sample, held.Pointer),
                step: static held => held.Mount.Moved(held.Sample, held.Pointer),
                commit: static held => held.Mount.Moved(held.Sample, held.Pointer),
                cancel: static held => held.Mount.Cancel());

        internal Mount Uncaptured()
            => mount.Routing.Capture.Map(capture => mount with { Routing = mount.Routing with { Capture = None }, Output = Output.Empty with { Effects = Some(capture.Cancelled) } }).IfNone(mount);

        internal Mount Tracked(PointerCapture.Part part, Reply reply)
            => mount.Replied(reply, track => mount.Routing with { Capture = track.Map(held => (PointerCapture)(part with { Track = held })) });

        // --- [PRESSES]

        private Mount Pressed(PointerSample sample, InputEvent.Pointer pointer)
            => mount.Dismissible.Rev().TakeWhile(held => !(mount.Scene.Frame(held.Layout.Path).Exists(frame => frame.Contains(sample.At))
                || ((held.Acts.IsEmpty || held.Acts.Exists(static act => act == Act.Press)) && held.Anchor.Bind(mount.Scene.Frame).Exists(frame => frame.Contains(sample.At))))) switch {
                    var outside when outside.IsEmpty => mount.Engaged(sample, pointer).IfNone(mount),
                    var outside when outside.Exists(static held => held.Layer.Modal) => mount.Closed(outside).Handled,
                    var outside => mount.Closed(outside).Handled.Then(next => next.Engaged(sample, pointer)),
                };

        private Option<Mount> Engaged(PointerSample sample, InputEvent.Pointer pointer) {
            Seq<Seq<Key>> hits = mount.Scene.Hit(sample.At);
            Gesture.Press press = new(sample.At, None, pointer.Clicks) { Modifiers = pointer.Modifiers, Trail = [sample] };
            return (from top in hits.Head
                    from scroller in mount.Thumb(top)
                    select (mount with { Routing = mount.Routing with { Capture = new PointerCapture.Handle(top, sample.At, scroller.Value) } }).Handled)
                || mount.Chained(mount.Scene.Chain(hits), hits.Head, Act.Press, sample.At, (owner, over) => mount.PressBegan(owner, over, press));
        }

        private Option<Mount> PressBegan(PartOwner owner, Seq<Key> over, Gesture.Press press)
            => owner.Part.Began(press, new HitTarget(mount.Scene, owner, over)).Map(reply => mount.Refocused(mount.Focusing(mount.Element(owner.Path, over), traversed: false))
                .Then(next => next.Replied(reply, track => next.Routing with { Capture = track.Map(held => (PointerCapture)new PointerCapture.Part(owner.Path, over, press, held)) })));

        // --- [DRAGS]

        private Mount Moved(PointerSample sample, InputEvent.Pointer pointer)
            => mount.Routing.Capture.Map(capture => capture.Switch(
                (Mount: pointer.Stroke.Phase == EditPhase.Commit ? mount with { Routing = mount.Routing with { Capture = None } } : mount, Sample: sample, Pointer: pointer),
                part: static (held, part) => held.Mount.Dragged(part, held.Sample, held.Pointer),
                handle: static (held, handle) => held.Mount.Slid(handle, held.Sample.At))).IfNone(mount);

        private Mount Dragged(PointerCapture.Part part, PointerSample sample, InputEvent.Pointer pointer)
            => part.Press.Updated(sample, mount.Scene.Index.Find(part.Owner).Map(static layout => layout.Style.Metrics[Metric.Slop]).IfNone(0f)) with { Modifiers = pointer.Modifiers, Ended = pointer.Stroke.Phase == EditPhase.Commit } switch {
                { Ended: true } press => mount.WithEffects(part.Track.Released(press) + part.Track.Lifted.Bind(lifting => mount.Received(sample.At, lifting.Keys, Some(part.Owner))).ToSeq()).Handled
                    .Then(next => press.Dragged.IsSome ? next : next.Picked(part.Owner)),
                var press when press == part.Press => mount.Handled,
                var press => mount.Tracked(part with { Press = press }, part.Track.Moved(press)).Then(next => next.Exited(press)),
            };

        private Option<Mount> Exited(Gesture.Press press)
            => from part in mount.Routing.Part
               from lifting in part.Track.Lifted
               where !mount.Scene.Covers(press.At)
               select mount with { Routing = mount.Routing with { Capture = None }, Output = Output.Empty with { Effects = Some(part.Track.Released(press)), Lifted = Some(new Lifted(lifting.Payload, press.At)) } };

        private Mount Slid(PointerCapture.Handle handle, SKPoint at)
            => mount.Scene.ScrollerAt(handle.Owner).Map(scroller => mount.Changed(mount.Scene.Adjust(scroller.Owner, _ => handle.Start + scroller.ThumbRatio * scroller.Axis.Of(at - handle.From)))).IfNone(mount).Handled;
    }
}
