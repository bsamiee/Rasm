using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PaneChanges {
    private sealed record Pane(
        Option<PaneChange.Backed> Backdrop, Option<PaneChange.Painted> Paint, Option<PaneChange.Placed> Slots, Option<PaneChange.Spoken> Speech) {
        internal static Pane Empty { get; } = new(None, None, None, None);
    }

    private sealed record Step(PaneChange Change, HostLedger Next);

    private sealed record Plan(HostLedger Next, Seq<Step> Steps, Seq<(PaneChange Change, Option<PaneTicket> Ticket)> Actions);

    private HashMap<Key, Pane> _shown;
    private HashMap<PaneTicket, AccessibilityTree> _speaking;
    private bool _projecting;
    private bool _closed;

    internal HostLedger Ledger { get; private set; } = HostLedger.Empty;

    internal IO<Unit> Apply(
        IPaneHost host, Seq<PaneChange> changes,
        Func<PaneChange, HostLedger, Option<PaneTicket>, IO<Unit>> present,
        Action<Error> report) {
        return from plan in IO.lift(() => Fault.Unless(!_projecting && !_closed, SkiaReason.Refused, changes)
                   .Bind(_ => Planned(changes)))
               from projected in Presented(host, plan.Steps, present)
               from actioned in plan.Actions.IterM(Act)
               select unit;

        IO<Unit> Act((PaneChange Change, Option<PaneTicket> Ticket) action)
            => IO.lift(() => Actioned(action, present)).Flatten()
                .Catch(error => IO.lift(() => report(error))).As();
    }

    internal Option<AccessibilityTree> Speech(PaneTicket ticket) => _speaking.Find(ticket);

    internal bool Admits(HostSignal signal)
        => !_closed && (signal is not HostSignal.Received received || (!_projecting && Ledger.Panes.ContainsKey(received.Pane)));

    private IO<Unit> Actioned(
        (PaneChange Change, Option<PaneTicket> Ticket) action,
        Func<PaneChange, HostLedger, Option<PaneTicket>, IO<Unit>> present)
        => _closed || !action.Ticket.ForAll(Ledger.Owns) ? unitIO
            : action.Change is PaneChange.Spoken spoken
                ? _shown.Find(spoken.Pane).Bind(static pane => pane.Speech).Match(
                    Some: current => present(current with { Notices = spoken.Notices }, Ledger, action.Ticket),
                    None: static () => unitIO)
                : present(action.Change, Ledger, action.Ticket);

    private Fin<Plan> Planned(Seq<PaneChange> changes)
        => changes.FoldM(new Plan(Ledger, [], []), static (plan, change) =>
            plan.Next.Apply([change], Supported).Map(step => change switch {
                PaneChange.Spoken { Notices.IsEmpty: false } spoken => new Plan(
                    step.Next, plan.Steps.Add(new Step(spoken with { Notices = [] }, step.Next)),
                    plan.Actions.Add((spoken, step.Next.Panes[spoken.Pane].Ticket))),
                PaneChange.Opened or PaneChange.Closed or PaneChange.Moved or PaneChange.Backed or PaneChange.Touchable
                    or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing
                    or PaneChange.Entering or PaneChange.Focused => new Plan(step.Next, plan.Steps.Add(new Step(change, step.Next)), plan.Actions),
                PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing =>
                    new Plan(step.Next, plan.Steps, plan.Actions + step.Actions),
            })).As();

    private IO<Unit> Presented(IPaneHost host, Seq<Step> steps, Func<PaneChange, HostLedger, Option<PaneTicket>, IO<Unit>> present) {
        HostLedger initial = Ledger;
        HashMap<Key, Pane> shown = _shown;
        Seq<Step> attempted = [];
        Seq<ResourceLease> pins = [];
        Seq<Key> superseded = steps.Choose(static step => step.Change is PaneChange.Painted paint ? Some(paint.Pane)
            : step.Change is PaneChange.Closed close ? Some(close.Pane) : None).Distinct();

        return IO.lift(() => {
            _projecting = true;
            _speaking = steps.Fold(HashMap<PaneTicket, AccessibilityTree>(), static (trees, step) =>
                step.Change is PaneChange.Spoken spoken ? trees.AddOrUpdate(step.Next.Panes[spoken.Pane].Ticket, spoken.Tree) : trees);
        })
            .Bind(_ => superseded.IterM(key => IO.lift(() => shown.Find(key).Bind(static pane => pane.Paint)
                .Iter(paint => pins = pins.Add(paint.Painting.Retain())))))
            .Bind(_ => steps.IterM(step => IO.lift(() => attempted = attempted.Add(step)).Bind(recorded => Projected(step, present))))
            .Catch(error => _closed || attempted.IsEmpty
                ? IO.fail<Unit>(error)
                : Restored(initial, shown, attempted, present).Try().runFin.As().Bind(outcome => IO.fail<Unit>(
                    outcome.Match(Succ: _ => attempted.Last.Exists(static step => step.Change is PaneChange.Closed)
                        ? error : new PaneApplyRestored(host, error), Fail: cleanup => error + cleanup))))
            .Ensuring(_ => Releasing(pins.Map(static pin => IO.lift(pin.Dispose))
                .Add(IO.lift(() => {
                    _speaking = [];
                    _projecting = false;
                }))))
            .Uninterrupted;
    }

    private IO<Unit> Projected(Step step, Func<PaneChange, HostLedger, Option<PaneTicket>, IO<Unit>> present)
        => IO.lift(() => present(step.Change, step.Next, None)).Flatten()
            .Bind(_ => IO.lift(() => Fault.Unless(!_closed, SkiaReason.Refused, step.Change).Map(admitted => {
                Ledger = step.Next;
                _shown = step.Change switch {
                    PaneChange.Closed close => _shown.Remove(close.Pane),
                    PaneChange.Backed back => Updated(back.Pane, pane => pane with { Backdrop = back }),
                    PaneChange.Painted paint => Updated(paint.Pane, pane => pane with { Paint = paint with { Damage = [] } }),
                    PaneChange.Placed place => Updated(place.Pane, pane => pane with { Slots = place }),
                    PaneChange.Spoken speech => Updated(speech.Pane, pane => pane with { Speech = speech with { Notices = [] } }),
                    PaneChange.Opened or PaneChange.Moved or PaneChange.Touchable or PaneChange.Pointing or PaneChange.Entering
                        or PaneChange.Focused or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => _shown,
                };
                return unit;
            })))
            .Ensuring(outcome => outcome.IsSucc || _closed ? unitIO : step.Change switch {
                PaneChange.Opened open => IO.lift(() => step.Next.Apply([new PaneChange.Closed(open.Pane)], Supported)
                    .Map(burned => ignore(Ledger = burned.Next))),
                PaneChange.Closed close => IO.lift(() => {
                    Ledger = step.Next;
                    _shown = _shown.Remove(close.Pane);
                }),
                PaneChange.Moved or PaneChange.Backed or PaneChange.Touchable or PaneChange.Painted or PaneChange.Placed
                    or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused
                    or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => unitIO,
            })
            .Uninterrupted;

    private HashMap<Key, Pane> Updated(Key key, Func<Pane, Pane> update)
        => _shown.AddOrUpdate(key, update(_shown.Find(key).IfNone(Pane.Empty)));

    private IO<Unit> Restored(
        HostLedger initial, HashMap<Key, Pane> shown, Seq<Step> attempted,
        Func<PaneChange, HostLedger, Option<PaneTicket>, IO<Unit>> present) {
        _speaking = [];
        HashSet<Key> affected = toHashSet(attempted.Choose(static step => PaneOf(step.Change)));
        HashSet<Key> unpainted = toHashSet(attempted.Choose(static step => step.Change is PaneChange.Painted paint ? Some(paint.Pane) : None)
            .Filter(key => shown.Find(key).ForAll(static pane => pane.Paint.IsNone)));
        Seq<PaneSeat> prior = toSeq(initial.Panes.Values.Where(seat => affected.Contains(seat.Ticket.Pane))
            .OrderBy(static seat => seat.StackOrder)).Strict();
        Seq<PaneChange> retire = toSeq(Ledger.Panes.Values).Filter(seat => affected.Contains(seat.Ticket.Pane)
                && (unpainted.Contains(seat.Ticket.Pane) || !initial.Owns(seat.Ticket)))
            .Map(static PaneChange (seat) => new PaneChange.Closed(seat.Ticket.Pane)).Strict();
        Seq<PaneChange> open = prior.Filter(seat => unpainted.Contains(seat.Ticket.Pane) || !Ledger.Owns(seat.Ticket))
            .Map(static PaneChange (seat) => new PaneChange.Opened(seat.Ticket.Pane, seat.Plane)).Strict();
        Seq<PaneChange> restore = prior.Bind(seat => {
            Key key = seat.Ticket.Pane;
            Pane pane = shown.Find(key).IfNone(Pane.Empty);
            return Seq<PaneChange>(
                seat.Placement.IfNone(() => new PaneChange.Moved(key, None, SKRect.Empty, SKRect.Empty, 0f)),
                pane.Backdrop.IfNone(() => new PaneChange.Backed(key, [])),
                new PaneChange.Touchable(key, seat.Touches),
                pane.Speech.IfNone(() => new PaneChange.Spoken(key, AccessibilityTree.Empty, [])),
                pane.Slots.IfNone(() => new PaneChange.Placed(key, [])))
                + pane.Paint.Map(static PaneChange (paint) => paint).ToSeq();
        }).Strict();
        return Releasing((retire + open + restore + Seq<PaneChange>(
            new PaneChange.Entering(initial.Entering), new PaneChange.Pointing(initial.Cursor), new PaneChange.Focused(initial.Focused)))
            .Map(change => IO.lift(() => Fault.Unless(!_closed, SkiaReason.Refused, change)
                    .Bind(_ => change is PaneChange.Opened opened
                        ? initial.Panes.Find(opened.Pane).ToFin(Fault.Of(SkiaReason.Missing, opened.Pane))
                            .Bind(prior => Ledger.Reopened(prior, Supported))
                        : Ledger.Apply([change], Supported)))
                .Bind(step => Projected(new Step(change, step.Next), present))))
            .Map(_ => ignore(_shown = shown));
    }

    private static Option<Key> PaneOf(PaneChange change)
        => change switch {
            PaneChange.Opened opened => Some(opened.Pane),
            PaneChange.Closed closed => Some(closed.Pane),
            PaneChange.Moved moved => Some(moved.Pane),
            PaneChange.Backed backed => Some(backed.Pane),
            PaneChange.Touchable touchable => Some(touchable.Pane),
            PaneChange.Painted painted => Some(painted.Pane),
            PaneChange.Placed placed => Some(placed.Pane),
            PaneChange.Spoken spoken => Some(spoken.Pane),
            PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted
                or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => None,
        };

    internal Unit Responded(PaneTicket ticket, Func<Option<InputEvent>> read, Func<HostSignal, bool> send, Action<Error> report)
        => !_closed && !_projecting && Ledger.Owns(ticket)
            ? PaneHost.Observed(Try.lift(read).Run(), nameof(Responded), Some(report)).IfFail(Option<InputEvent>.None)
                .Filter(_ => !_closed && !_projecting && Ledger.Owns(ticket))
                .Iter(input => ignore(send(new HostSignal.Received(ticket.Pane, input))))
            : unit;

    internal static IO<Unit> Releasing(Seq<IO<Unit>> steps)
        => steps.FoldM(Option<Error>.None, static (prior, step) => step.Map(_ => prior)
            .Catch(error => IO.pure(Some(prior.Fold(error, static (next, earlier) => earlier + next)))))
            .Bind(static errors => errors.Match(Some: IO.fail<Unit>, None: static () => unitIO)).Uninterrupted;

    internal void Clear() {
        _closed = true;
        Ledger = Ledger.Cleared();
        _shown = [];
        _speaking = [];
    }

    private static bool Supported(PanePlane plane) => plane != PanePlane.Framed;
}
