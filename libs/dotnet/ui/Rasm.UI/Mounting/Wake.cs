using Rasm.UI.Editing;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Wake {

    // --- [CASES]

    public sealed record Event : Wake;

    public sealed record Frame : Wake;

    public sealed record At(NodaTime.Duration Due) : Wake;

    // --- [OPERATIONS]

    internal Wake Sooner(Wake other)
        => (this, other) switch {
            (Frame, Wake) or (Wake, Frame) => new Frame(),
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

    internal Countdown Held(bool held, NodaTime.Duration now)
        => Deadline.Map(deadline => deadline - now).Match(
            Some: left => (held, left > NodaTime.Duration.Zero) switch {
                (true, true) => new Countdown(left, None),
                _ => this,
            },
            None: () => (held, Left > NodaTime.Duration.Zero) switch {
                (false, true) => Started(Left, now),
                _ => this,
            });

    internal static Countdown Started(NodaTime.Duration left, NodaTime.Duration now) => new(left, Some(now));
}

internal sealed record Timers {
    internal static Timers Idle { get; } = new();

    internal HashMap<Seq<Key>, Countdown> Expiries { get; init; }
    internal HashMap<Seq<Key>, Countdown> Hovers { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Rest { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Repeats { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Held { get; init; }
    internal Option<Countdown> Chord { get; init; }

    internal Option<NodaTime.Duration> Due
        => (toSeq(Expiries.Values) + toSeq(Hovers.Values) + Rest.Map(static held => held.Countdown).ToSeq() + Repeats.Map(static held => held.Countdown).ToSeq() + Held.Map(static held => held.Countdown).ToSeq() + Chord.ToSeq())
            .Choose(static countdown => countdown.Deadline)
            .Min<Seq, NodaTime.Duration>();

    internal Timers Rearmed(HitMap map, Option<(Key Pane, SKPoint At)> pointer, HashMap<Seq<Key>, NodaTime.Duration> hovering,
        Option<(Seq<Key> Node, NodaTime.Duration Wait)> resting, Option<(Seq<Key> Node, NodaTime.Duration Wait)> repeating, Option<(Seq<Key> Node, NodaTime.Duration Wait)> holding,
        Option<NodaTime.Duration> chord, NodaTime.Duration now)
        => this with {
            Expiries = toHashMap(map.Panes.Bind(static pane => pane.Tree.Expiring.Map(layout => (Tree: pane.Tree, Layout: layout))).Choose(held => held.Layout.View.Behavior.Expires.Map(expiry => (held.Layout.Path,
                Expiries.Find(held.Layout.Path).IfNone(() => Countdown.Started(expiry.Lifetime, now))
                    .Held(held: pointer.Exists(at => at.Pane == held.Tree.Pane && held.Tree.Visible(held.Layout.Path).Exists(shown => shown.Contains(at.At))), now))))),
            Hovers = hovering.Map((path, delay) => Hovers.Find(path).IfNone(() => Countdown.Started(delay, now))),
            Rest = Armed(Rest, resting, now),
            Repeats = Armed(Repeats, repeating, now),
            Held = Armed(Held, holding, now),
            Chord = chord.Map(static due => new Countdown(NodaTime.Duration.Zero, Some(due))),
        };

    internal Timers Elapsed(NodaTime.Duration now)
        => this with {
            Expiries = Expiries.Map(countdown => countdown.Elapsed(now) switch {
                true => Countdown.Expired,
                false => countdown,
            }),
            Hovers = Hovers.Filter(countdown => !countdown.Elapsed(now)),
            Rest = Rest.Filter(held => !held.Countdown.Elapsed(now)),
            Repeats = Repeats.Filter(held => !held.Countdown.Elapsed(now)),
            Held = Held.Filter(held => !held.Countdown.Elapsed(now)),
            Chord = Chord.Filter(countdown => !countdown.Elapsed(now)),
        };

    private static Option<(Seq<Key> Node, Countdown Countdown)> Armed(Option<(Seq<Key> Node, Countdown Countdown)> held, Option<(Seq<Key> Node, NodaTime.Duration Wait)> wanted, NodaTime.Duration now)
        => wanted.Map(next => held.Filter(kept => kept.Node == next.Node).IfNone(() => (next.Node, Countdown.Started(next.Wait, now))));
}
