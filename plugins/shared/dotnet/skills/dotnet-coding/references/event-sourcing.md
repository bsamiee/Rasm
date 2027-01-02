# [EVENT_SOURCING]

Event sourcing stores the transitions of an entity as an ordered history and derives every snapshot from it.

## [01]-[FIT]

Event sourcing fits entities with meaningful occurrences that drive more than one consequence, and with command and query shapes that differ. Valid-time storage fits attributes with validity intervals, and renamed create, update, and delete operations stay rows.

## [02]-[EVENTS]

Events are past-tense cases of one closed union, each holding the minimum its transition needs, and transient notifications stay out of it. Facts every event shares (entity id, time) sit on a stored record around the case:

```csharp
internal closed record Event {
    internal sealed record Created(string Code, decimal Limit) : Event;
    internal sealed record Credited(decimal Amount) : Event;
    internal sealed record Debited(decimal Amount, string Target) : Event;
    internal sealed record Frozen : Event;
}
```

Relational event tables hold entity id, time, and event type as columns beside one serialized payload column, and the columns serve order and time filters.

## [03]-[STATE]

Command state holds only what decides a command, with one case per status and the data each status proves. One transition function serves a live event and a replayed one:

```csharp
internal closed record Entry {
    internal sealed record Active(string Code, decimal Balance, decimal Limit) : Entry;
    internal sealed record Frozen(Active Held) : Entry;

    public Entry Applied(Event change)
        => (this, change) switch {
            (Active active, Event.Credited { Amount: var amount }) => active with { Balance = active.Balance + amount },
            (Active active, Event.Debited { Amount: var amount }) => active with { Balance = active.Balance - amount },
            (Active active, Event.Frozen) => new Frozen(active),
            (Frozen, _) or (_, Event.Created) => this,
        };

    public static Option<Entry> Rebuilt(Seq<Event> history)
        => history.Head
            .Bind(static head => head switch { Event.Created created => Some<Entry>(new Active(created.Code, 0m, created.Limit)), _ => None })
            .Map(first => history.Tail.Fold(first, static (entry, change) => entry.Applied(change)));
}
```

- Histories arrive in occurrence order, and an empty one means no entity is recorded
- Snapshots at a past time fold the events before it

## [04]-[COMMANDS]

Commands are requests a rule can reject. The rule returns its event, and the workflow saves that event before it adopts the next snapshot:

```csharp
internal sealed record Histories(Func<Id<Entry>, IO<Seq<Event>>> Load, Func<Id<Entry>, Event, IO<Unit>> Save) {
    public IO<Entry> Debit(Id<Entry> id, decimal amount, string target)
        => from valid in IO.lift(Positive<decimal>.From(amount))
           from history in Load(id)
           from entry in IO.lift(Entry.Rebuilt(history).ToFin(new Rejected.Missing<Id<Entry>>(id)))
           from change in IO.lift(Debited(entry, valid.To(), target))
           from _ in Save(id, change)
           select entry.Applied(change);

    private static Fin<Event> Debited(Entry entry, decimal amount, string target)
        => entry switch {
            Entry.Active { Balance: var balance, Limit: var limit } when balance - amount >= limit => new Event.Debited(amount, target),
            Entry.Active { Balance: var balance } => new Rejected.Invalid<(decimal, decimal)>((balance, amount)),
            Entry.Frozen => new Rejected.Invalid<Entry>(entry),
        };
}
```

- Saving and publishing an event must be atomic, and durable subscriptions to the event store deliver at least once from the saved event alone
- Commands produce one event, and downstream handlers translate it into events of other entities
- Concurrent commands on one entity pass through one agent

## [05]-[QUERIES]

Query views derive from history: `Fold` computes totals, `Choose` keeps the events a view shows, and a time filter selects its period:

```csharp
internal sealed record Recorded(Id<Entry> Entry, Instant At, Event Event);

internal static class Statements {
    public static Seq<(Instant At, decimal Amount)> Rows(Interval period, Seq<Recorded> history)
        => history.Filter(recorded => period.Contains(recorded.At)).Choose(static recorded => recorded.Event switch {
            Event.Credited { Amount: var amount } => Some((recorded.At, amount)),
            Event.Debited { Amount: var amount } => Some((recorded.At, -amount)),
            Event.Created or Event.Frozen => None,
        });
}
```

Cached projections subscribe to new events and update incrementally, and the history rebuilds each of them.
