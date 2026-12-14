using Rasm.UI.Automation;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Acts {
    extension(Mount mount) {

        // --- [TARGETS]

        internal Option<Mount> Targeted(InputEvent.Perform perform)
            => perform.Target.Switch(
                (Mount: mount, Perform: perform, Gesture: new Gesture.Perform(perform.Act) { Modifiers = perform.Modifiers }),
                focused: static (held, _) => held.Mount.Bubbled(held.Gesture),
                at: static (held, at) => {
                    Seq<Seq<Key>> hits = held.Mount.Scene.Hit(at.Point);
                    return held.Mount.Chained(held.Mount.Scene.Chain(hits), hits.Head, held.Perform.Act, at.Point, (owner, over) => held.Mount.Performed(owner, over, held.Gesture));
                },
                element: static (held, element) => held.Mount.Addressed(held.Gesture, element.Id),
                surface: static (held, _) => held.Perform.Act.SwitchPartially(
                    held.Mount,
                    @default: static (_, _) => Option<Mount>.None,
                    next: static held => held.Traversing(None, 1, cycles: true),
                    previous: static held => held.Traversing(None, -1, cycles: true)));

        private Option<Mount> Addressed(Gesture.Perform gesture, Seq<Key> target)
            => gesture.Act.SwitchPartially(
                    (Mount: mount, Target: target),
                    @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Offset(held.Target, scroller => scroller.Navigated(toward))),
                    scrollToVisible: static held => Some(held.Mount.Changed(held.Mount.Scene.Reveal(held.Target))),
                    increment: static held => held.Mount.Offset(held.Target, static scroller => Some(scroller.Value + scroller.Step)),
                    decrement: static held => held.Mount.Offset(held.Target, static scroller => Some(scroller.Value - scroller.Step)))
                || mount.Chained(mount.Scene.Owners(target).Take(1).Map(owner => (Owner: owner, Hit: target)), Some(target), gesture.Act, None, (owner, over) => mount.Performed(owner, over, gesture));

        private Option<Mount> Bubbled(Gesture.Perform gesture)
            => mount.Walked(gesture.Act)
                || mount.Focused.Bind(focus => mount.Chained(mount.Scene.Owners(focus).Map(owner => (Owner: owner, Hit: focus)), Some(focus), gesture.Act, None, (owner, over) => mount.Performed(owner, over, gesture)))
                || mount.Defaulted(gesture.Act);

        private Option<Mount> Defaulted(Act act)
            => act.SwitchPartially(
                mount,
                @default: static (held, act) => act.Toward.Bind(toward => held.Focused.Bind(focus => held.Offset(focus, scroller => scroller.Navigated(toward))) || held.Navigated(toward)),
                confirm: static held => (held.Layers.Rev().Find(layer => held.Focused.Exists(layer.Holds)) | held.Layers.Last).Map(static layer => layer.Layout).IfNone(held.Scene.Layout).Preorder
                    .Find(layout => layout.Style.States.Contains(StyleState.Default) && held.Scene.EnabledPartAt(layout.Path).IsSome)
                    .Bind(target => held.Addressed(new Gesture.Perform(Act.Press), target.Path)),
                cancel: static held => held.Dismissible.Last.Map(layer => held.Closed([layer]).Handled),
                next: static held => held.Traversing(held.Focused, 1, held.Host.Cycles),
                previous: static held => held.Traversing(held.Focused, -1, held.Host.Cycles));

        private Option<Mount> Offset(Seq<Key> target, Func<Scroller, Option<float>> moved)
            => from scroller in mount.Scene.ScrollerAt(target)
               from value in moved(scroller)
               select mount.Changed(mount.Scene.Adjust(scroller.Owner, _ => value));

        // --- [FOCUS]

        private Option<Mount> Navigated(Bearing toward)
            => from focus in mount.Focused
               from origin in mount.Elements.Find(focus)
               from stop in mount.Stops.Find(stop => stop.Exists(element => element.Id == focus))
               from target in Routing.Toward(origin.Frame, stop.Filter(element => element.Id != focus).Map(static element => (Item: element.Id, element.Frame)), toward)
               select mount.Traversed(target);

        private Option<Mount> Traversing(Option<Seq<Key>> from, int sign, bool cycles) => Routing.Traversed(mount.Stops, from, sign, cycles).Map(mount.Traversed);

        private Mount Traversed(Seq<Key> element) => mount.Refocused(mount.Focusing(Some(element), traversed: true)).Handled;

        // --- [DATA]

        private Option<Mount> Walked(Act act)
            => from toward in act.Toward
               where toward.Along == PhysicalAxis.Horizontal
               from focus in mount.Focused
               from layout in mount.Scene.Index.Find(focus)
               from plot in Optional(layout.View as View.Plot)
               where plot.Crosshair.IsSome
               let was = mount.Nearest.Filter(near => near.Plot == focus).Map(static near => near.Data).IfNone([])
               let read = layout.Preorder.Choose(held =>
                   from series in held.View.Key
                   from figure in held.View.Traced
                   from datum in figure.Stepped(was.Find(series), toward.Granularity.Distance(1f, int.Max(1, figure.Shown(plot.Plane))).Map(static stride => (int)stride), toward.Sign)
                   from spoken in AutomationElement.Joined(held.View.Accessible.Label.ToSeq().Add(plot.Plane.Spoken(datum.Value, mount.Host.Culture)))
                   select (Series: series, Datum: datum, Spoken: spoken))
               where !read.IsEmpty
               select mount with {
                   Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))),
                   Output = Output.Empty with { Notices = [new AccessibilityNotice.Announced(mount.Host.Culture.TextInfo.Listed(read.Map(static held => held.Spoken)), Interrupts: false)], Effects = Some(Seq<IO<Unit>>()) },
               };
    }
}
