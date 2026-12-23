using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct PaneTicket(Key Pane, long Generation);

public sealed record PaneSeat(PaneTicket Ticket, PanePlane Plane, long StackOrder) {
    public Option<PaneChange.Moved> Placement { get; internal init; }
    public Seq<TouchShape> Touches { get; internal init; }

    public SKRect Frame => Placement.Map(static moved => moved.Frame).IfNone(SKRect.Empty);

    public Option<Key> Region => Placement.Bind(static moved => moved.Region);

    public bool Visible => Placement.Exists(static moved => moved is { Opacity: > 0f and < float.PositiveInfinity, Clip: { Width: > 0f, Height: > 0f } });

    public SKPoint ToLocal(SKPoint stage) => stage - Frame.Location;

    public bool Accepts(SKPoint stage, Touches needed)
        => Visible && Placement.Exists(moved => moved.Clip.Contains(stage)) && Touches.Exists(shape => shape.Accepts(ToLocal(stage), needed));
}

public sealed record HostStep(HostLedger Next, Seq<(PaneChange Change, Option<PaneTicket> Ticket)> Actions, bool Redraw);

public sealed record HostLedger {
    public static HostLedger Empty { get; } = new();

    public HashMap<Key, PaneSeat> Panes { get; private init; }
    public Option<Key> Focused { get; private init; }
    public Option<TextSession> Entering { get; private init; }
    public CursorShape Cursor { get; private init; } = CursorShape.Default;
    private long Generation { get; init; }

    public Option<Key> KeyboardOwner => Entering.Map(static session => session.Pane) || Focused;

    public bool Owns(PaneTicket ticket) => Find(ticket).IsSome;

    public Option<PaneSeat> Find(PaneTicket ticket)
        => ticket.Generation > 0L ? Panes.Find(ticket.Pane).Filter(seat => seat.Ticket == ticket) : None;

    public HostLedger Cleared() => Empty with { Generation = Generation };

    public Option<(PaneSeat Pane, SKPoint Local)> Hit(SKPoint stage, Touches needed, Func<PaneSeat, bool>? accept = null, Func<PaneSeat, int>? order = null)
        => Optional(Panes.Values.Where(pane => pane.Accepts(stage, needed) && (accept is null || accept(pane)))
            .MaxBy(pane => (order?.Invoke(pane) ?? 0, pane.StackOrder))).Map(pane => (pane, pane.ToLocal(stage)));

    public Fin<HostStep> Reopened(PaneSeat prior, Func<PanePlane, bool> supports)
        => Opened(prior.Ticket.Pane, prior.Plane, supports, Some(prior.StackOrder))
            .Map(static next => new HostStep(next, [], Redraw: false));

    public Fin<HostStep> Apply(Seq<PaneChange> changes, Func<PanePlane, bool> supports) {
        return changes.FoldM(new HostStep(this, [], Redraw: false), Step).As().Map(static step => step with {
            Actions = step.Actions.Filter(action => action.Ticket.ForAll(step.Next.Owns)).Strict(),
        });

        Fin<HostStep> Step(HostStep step, PaneChange change) {
            HostLedger next = step.Next;
            return change switch {
                PaneChange.Opened opened => next.Opened(opened.Pane, opened.Plane, supports)
                    .Map(ledger => step with { Next = ledger }),
                PaneChange.Moved moved => Found(moved.Pane).Map(seat => Updated(seat, seat with { Placement = moved })),
                PaneChange.Touchable touchable => Found(touchable.Pane).Map(seat => Updated(seat, seat with { Touches = touchable.Shapes.Strict() })),
                PaneChange.Backed backed => Redrawn(backed.Pane),
                PaneChange.Painted painted => Redrawn(painted.Pane),
                PaneChange.Placed placed => Found(placed.Pane).Map(_ => step),
                PaneChange.Spoken spoken => Found(spoken.Pane).Map(_ => step),
                PaneChange.Pointing pointing => step with { Next = next with { Cursor = pointing.Cursor } },
                PaneChange.Entering entering => Directed(entering.Session.Map(static session => session.Pane), next with { Entering = entering.Session }),
                PaneChange.Focused focused => Directed(focused.Pane, next with { Focused = focused.Pane }),
                PaneChange.Lifted lifted => Requested(lifted.Pane),
                PaneChange.Pasting pasting => Requested(pasting.Pane),
                PaneChange.Browsing browsing => Requested(browsing.Pane),
                PaneChange.Copied => step with { Actions = step.Actions.Add((change, None)) },
                PaneChange.Closed closed => Found(closed.Pane).Map(seat => step with {
                    Next = next with {
                        Panes = next.Panes.Remove(closed.Pane),
                        Focused = next.Focused.Filter(key => key != closed.Pane),
                        Entering = next.Entering.Filter(session => session.Pane != closed.Pane),
                    },
                    Redraw = step.Redraw || seat.Visible,
                }),
            };

            Fin<PaneSeat> Found(Key pane) => next.Panes.Find(pane).ToFin(Fault.Of(SkiaReason.Missing, pane));

            HostStep Updated(PaneSeat prior, PaneSeat seat) => step with {
                Next = next with { Panes = next.Panes.SetItem(seat.Ticket.Pane, seat) },
                Redraw = step.Redraw || (prior.Placement != seat.Placement && (prior.Visible || seat.Visible)),
            };

            Fin<HostStep> Redrawn(Key pane) => Found(pane).Map(seat => step with { Redraw = step.Redraw || seat.Visible });

            Fin<HostStep> Directed(Option<Key> pane, HostLedger successor) => pane.Traverse(Found).As().Map(_ => step with { Next = successor });

            Fin<HostStep> Requested(Key pane) => Found(pane).Map(seat => step with { Actions = step.Actions.Add((change, Some(seat.Ticket))) });
        }
    }

    private Fin<HostLedger> Opened(Key pane, PanePlane plane, Func<PanePlane, bool> supports, Option<long> order = default)
        => from supported in Fault.Unless(supports(plane), SkiaReason.Refused, plane)
           from fresh in Fault.Unless(!Panes.ContainsKey(pane), SkiaReason.Repeated, pane)
           let issued = Generation + 1L
           select this with {
               Panes = Panes.Add(pane, new PaneSeat(new PaneTicket(pane, issued), plane, order.IfNone(issued))),
               Generation = issued,
           };
}
