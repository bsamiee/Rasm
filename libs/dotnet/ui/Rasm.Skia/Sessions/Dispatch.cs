using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Typography;

namespace Rasm.Skia.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Dispatch(Seq<HostRequest> Requests, Seq<IO<Unit>> Effects, FrameSchedule Schedule) : Monoid<Dispatch> {
    public static Dispatch Empty { get; } = new([], [], new FrameSchedule.Event());

    public bool Taken { get; init; }
    public Seq<IO<HostRequest>> Lifted { get; init; }

    internal HashMap<Key, Damage> Damaged { get; init; }

    // --- [TRANSITIONS]

    public Dispatch Combine(Dispatch rhs)
        => new(Requests + rhs.Requests, Effects + rhs.Effects, Schedule.Sooner(rhs.Schedule)) {
            Taken = Taken || rhs.Taken,
            Lifted = Lifted + rhs.Lifted,
            Damaged = Damaged.Union(rhs.Damaged, static (_, left, right) => left.Combine(right)),
        };

    internal Dispatch Damaging(Key pane, Damage damage) => this with { Damaged = Damaged.AddOrUpdate(pane, held => held.Combine(damage), () => damage) };

    internal Dispatch Requesting(HostRequest request) => this with { Requests = Requests.Add(request) };

    // --- [FOCUS]

    internal Dispatch Settled(Mount before, Mount after, FrameSchedule schedule) {
        HitMap map = after.Laid.Map;
        Option<Seq<Key>> prior = before.Keys.Focused;
        Option<Seq<Key>> next = after.Keys.Focused;
        Option<(Seq<Key> Path, TextSelection Selection)> priorText = Draft(before);
        Option<(Seq<Key> Path, TextSelection Selection)> nextText = Draft(after);
        Seq<Seq<Key>> changed = (prior == next ? [] : Seq(prior, next).Somes())
            + (priorText == nextText ? [] : Seq(priorText, nextText).Somes().Map(static draft => draft.Path));
        Dispatch damaged = changed.Distinct().Fold(this with { Schedule = schedule }, (held, path) =>
            (from tree in path.Head.Bind(map.Presented)
             from bounds in tree.Bounds(path)
             select held.Damaging(tree.Pane, new Damage([bounds]))).IfNone(held));
        return (from capture in after.Pointers.Capture
                where !after.Pointers.Tracking.Exists(static tracking => tracking.Press.Bypasses)
                from stop in after.Pointers.ActiveTrack.Bind(static track => track.Detent)
                where after.Pointers.Pressed != before.Pointers.Pressed || before.Pointers.ActiveTrack.Bind(static track => track.Detent) != Some(stop)
                let limit = map.Node(capture.Owner).Bind(static layout => layout.View.Case<View.Plotted>()).Exists(plot =>
                    plot.Plane.Dimensions.Exists(axis => axis.Along.Of(stop) is var value && (value == axis.Axis.Domain.From || value == axis.Axis.Domain.To)))
                select damaged.Requesting(new HostRequest.Haptic(limit ? DetentKind.Limit : DetentKind.Alignment))).IfNone(damaged);

        static Option<(Seq<Key> Path, TextSelection Selection)> Draft(Mount held)
            => from session in held.Keys.Entering
               from owner in held.Keys.Focused.Bind(held.Laid.Map.Owner)
               select (owner.Path, session.Selection);
    }
}
