using Rasm.Editing;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record FrameSchedule {
    public sealed record Event : FrameSchedule;

    public sealed record Frame : FrameSchedule;

    public sealed record At(NodaTime.Duration Due) : FrameSchedule;

    internal FrameSchedule Sooner(FrameSchedule other)
        => (this, other) switch {
            (Frame, FrameSchedule) or (FrameSchedule, Frame) => new Frame(),
            (At first, At second) => new At(NodaTime.Duration.Min(first.Due, second.Due)),
            (At first, Event) => first,
            (Event, At second) => second,
            (Event, Event) => new Event(),
        };
}

internal sealed record Countdown(NodaTime.Duration Left, Option<NodaTime.Duration> Since) {
    internal static Countdown Expired { get; } = new(NodaTime.Duration.Zero, None);

    internal Option<NodaTime.Duration> Deadline => Since.Map(since => since + Left);

    internal bool Elapsed(NodaTime.Duration now) => Deadline.Exists(deadline => deadline <= now);

    internal Countdown Observed(Pointers pointers, PaneTree tree, Seq<Key> path, NodaTime.Duration now)
        => (pointers.Pointer.Exists(at => at.Pane == tree.Pane && tree.Visible(path).Exists(shown => shown.Contains(at.At))), Since.IsSome) switch {
            (true, true) => Deadline.Filter(due => due > now).Map(due => new Countdown(due - now, None)).IfNone(this),
            (false, false) when Left > NodaTime.Duration.Zero => this with { Since = Some(now) },
            _ => this,
        };
}

internal sealed record Timers {
    internal static Timers Idle { get; } = new();

    internal HashMap<Seq<Key>, Countdown> Expiries { get; private init; }
    internal HashMap<Seq<Key>, NodaTime.Duration> Hovers { get; private init; }
    internal Option<(Seq<Key> Node, NodaTime.Duration Due)> Rest { get; private init; }
    internal Option<(Seq<Key> Node, NodaTime.Duration Due)> Repeats { get; private init; }
    internal Option<(Seq<Key> Node, NodaTime.Duration Due)> Held { get; private init; }
    internal Option<(Seq<Key> Node, NodaTime.Duration Due)> Holding { get; private init; }

    internal FrameSchedule Next(Keyboard keys)
        => (toSeq(Expiries.Values).Choose(static countdown => countdown.Deadline) + toSeq(Hovers.Values)
            + Seq(Rest, Repeats, Held, Holding).Somes().Map(static timer => timer.Due)
            + keys.Pending.Map(static pending => pending.Due).ToSeq()).Min<Seq, NodaTime.Duration>()
            .Match(Some: static due => (FrameSchedule)new FrameSchedule.At(due), None: static () => new FrameSchedule.Event());

    internal Timers Rearmed(Mount mount, NodaTime.Duration now) {
        HitMap map = mount.Laid.Map;
        Pointers pointers = mount.Pointers;
        Option<PointerCapture.Tracking> pressed = pointers.Tracking.Filter(static tracking => tracking.Press.Dragged.IsNone);
        return new Timers {
            Expiries = toHashMap(map.Panes.Bind(pane => pane.Tree.Expiring.Choose(layout => layout.View.Behavior.Expires.Map(expiry =>
                (layout.Path, Expiries.Find(layout.Path).IfNone(() => new Countdown(expiry.Lifetime, Some(now))).Observed(pointers, pane.Tree, layout.Path, now)))))),
            Hovers = mount.Laid.Openings.Pending(map, pointers.Pointer).Map((path, delay) => Hovers.Find(path).IfNone(() => now + delay)),
            Rest = Armed(Rest, from path in mount.HelpTarget
                               where pointers.HelpDismissed != Some(path) && pointers.Help.ForAll(help => help.Node != path)
                               select (path, mount.Waits.Rest)),
            Repeats = Armed(Repeats, from tracking in pressed
                                     from owner in map.EnabledInteractionAt(tracking.Owner)
                                     from button in Optional(owner.Interaction as Interaction.Press)
                                     from every in button.Repeats
                                     select (tracking.Owner, every)),
            Held = Armed(Held, from tracking in pressed
                               where !tracking.Opened
                               from view in tracking.Owner.Inits.Rev().Choose(prefix => map.Triggers.Find(held => held.Anchor == prefix && held.Opening.Trigger is Trigger.Held)).Head
                               select (view.Anchor, mount.Waits.Held)),
            Holding = Armed(Holding, from tracking in pressed
                                     where !tracking.Rested && mount.Laid.FadesWhileHeld
                                     from owner in map.EnabledInteractionAt(tracking.Owner)
                                     where owner.Interaction.Edits
                                     select (tracking.Owner, mount.Waits.Held)),
        };

        Option<(Seq<Key> Node, NodaTime.Duration Due)> Armed(Option<(Seq<Key> Node, NodaTime.Duration Due)> held, Option<(Seq<Key> Node, NodaTime.Duration Wait)> wanted)
            => wanted.Map(next => held.Filter(kept => kept.Node == next.Node).IfNone(() => (next.Node, now + next.Wait)));
    }

    internal Timers Elapsed(NodaTime.Duration now)
        => new() {
            Expiries = Expiries.Map(countdown => countdown.Elapsed(now) ? Countdown.Expired : countdown),
            Hovers = Hovers.Filter(due => due > now),
            Rest = Rest.Filter(held => held.Due > now),
            Repeats = Repeats.Filter(held => held.Due > now),
            Held = Held.Filter(held => held.Due > now),
            Holding = Holding.Filter(held => held.Due > now),
        };
}
