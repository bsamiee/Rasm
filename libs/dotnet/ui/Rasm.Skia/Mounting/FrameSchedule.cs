using Rasm.Skia.Editing;
using Rasm.Skia.Parts;

namespace Rasm.Skia.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record FrameSchedule {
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

public sealed record Waits {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Chord { get; init; } = NodaTime.Duration.FromSeconds(2);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public (NodaTime.Duration Least, NodaTime.Duration Each) Reading { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));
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
        Option<PointerCapture.Part> pressed = pointers.Part.Filter(static part => part.Press.Dragged.IsNone);
        return new Timers {
            Expiries = toHashMap(map.Panes.Bind(pane => pane.Tree.Expiring.Choose(layout => layout.View.Behavior.Expires.Map(expiry =>
                (layout.Path, Expiries.Find(layout.Path).IfNone(() => new Countdown(expiry.Lifetime, Some(now))).Observed(pointers, pane.Tree, layout.Path, now)))))),
            Hovers = mount.Laid.Openings.Pending(map, pointers.Pointer).Map((path, delay) => Hovers.Find(path).IfNone(() => now + delay)),
            Rest = Armed(Rest, from path in mount.HelpTarget
                               where pointers.HelpDismissed != Some(path) && pointers.Help.ForAll(help => help.Node != path)
                               select (path, mount.Waits.Rest)),
            Repeats = Armed(Repeats, from part in pressed
                                     from owner in map.EnabledPartAt(part.Owner)
                                     from button in Optional(owner.Part as Part.Press)
                                     from every in button.Repeats
                                     select (part.Owner, every)),
            Held = Armed(Held, from part in pressed
                               where !part.Opened
                               from view in part.Owner.Inits.Rev().Choose(prefix => map.Triggers.Find(held => held.Anchor == prefix && held.Opening.Trigger is Trigger.Held)).Head
                               select (view.Anchor, mount.Waits.Held)),
            Holding = Armed(Holding, from part in pressed
                                     where !part.Rested && mount.Laid.FadesWhileHeld
                                     from owner in map.EnabledPartAt(part.Owner)
                                     where owner.Edits
                                     select (part.Owner, mount.Waits.Held)),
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
