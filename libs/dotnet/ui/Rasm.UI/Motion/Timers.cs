using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Motion;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Expiry(NodaTime.Duration Lifetime, IO<Unit> Elapsed);

internal sealed record Countdown(NodaTime.Duration Left, Option<NodaTime.Duration> Since) {
    internal static Countdown Expired { get; } = new(NodaTime.Duration.Zero, None);

    internal Option<NodaTime.Duration> Deadline => Since.Map(since => since + Left);

    internal bool Elapsed(NodaTime.Duration now) => Deadline.Exists(deadline => deadline <= now);

    internal Countdown Held(bool held, NodaTime.Duration now)
        => Deadline.Map(deadline => deadline - now).Match(
            Some: left => held && left > NodaTime.Duration.Zero ? new Countdown(left, None) : this,
            None: () => !held && Left > NodaTime.Duration.Zero ? Started(Left, now) : this);

    internal static Countdown Started(NodaTime.Duration left, NodaTime.Duration now) => new(left, Some(now));
}

internal sealed record Timers {
    internal static Timers Idle { get; } = new();

    internal HashMap<Seq<Key>, Countdown> Expiries { get; init; }
    internal HashMap<Seq<Key>, Countdown> Hovers { get; init; }

    internal Option<NodaTime.Duration> Due => Seq(Expiries, Hovers).Bind(static held => toSeq(held.Values)).Choose(static countdown => countdown.Deadline).Min<Seq, NodaTime.Duration>();

    internal Timers Rearmed(Scene scene, Option<SKPoint> pointer, HashMap<Seq<Key>, NodaTime.Duration> hovering, NodaTime.Duration now)
        => this with {
            Expiries = toHashMap(scene.Expiring.Choose(layout => layout.View.Expires.Map(expiry => (layout.Path,
                Expiries.Find(layout.Path).IfNone(() => Countdown.Started(expiry.Lifetime, now))
                    .Held(held: pointer.Exists(at => scene.Visible(layout.Path).Exists(shown => shown.Contains(at))), now))))),
            Hovers = hovering.Map((path, delay) => Hovers.Find(path).IfNone(() => Countdown.Started(delay, now))),
        };
}
