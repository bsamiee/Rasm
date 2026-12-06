# [EVENT_SOURCING]

Overwritten rows are shared mutable state even under a stateless server process, functional design applies to persisted data as to in-memory values. Event sourcing stores the transitions of an entity as an ordered history and derives every snapshot from it.

## [01]-[STORAGE]

Append-only storage replaces updates and deletes with appends: existing data stays as written, new information is recorded as additional data, history stays available for audit, analysis, and reconstruction, and appends avoid the write contention of concurrent overwrites of one record. Event sourcing stores an ordered history of things that happened, and valid-time storage stores facts with the intervals during which they are valid. Event sourcing focuses on transitions rather than snapshots, and the current state is derived data:

```text
initial state = Create(first event)
current state = remaining events.Fold(initial state, Apply)
```

Compared snapshots show that state changed and not why, while the event with the prior state decides the next state. Keeping every historical snapshot repeats every unchanged value and still needs a comparison to explain a change, and the event history records the transition itself and derives whichever snapshot is needed.

## [02]-[EVENTS]

Events are immutable, serializable data objects holding the minimum information about something that already happened:
- Names are past tense (`Created`, `Credited`, `Debited`, `Frozen`)
- Events cannot be rejected or changed
- Payloads describe the occurrence, not a mutable entity snapshot
- Events that cause state transitions belong in the persistent history, and transient notifications stay distinct from them

Each event is a sealed record case nested in one abstract partial base that `[RegularUnion]` closes, and the shared identity sits on the base through a private constructor that the cases pass it to:

```csharp
[RegularUnion]
internal abstract partial record Event {
    private Event(Guid entryId) => EntryId = entryId;

    public Guid EntryId { get; }

    internal sealed record Created(Guid EntryId, string Code, decimal Limit) : Event(EntryId);
    internal sealed record Credited(Guid EntryId, decimal Amount) : Event(EntryId);
    internal sealed record Debited(Guid EntryId, decimal Amount, string Target) : Event(EntryId);
    internal sealed record Frozen(Guid EntryId) : Event(EntryId);
}
```

Event types have different payload shapes, the storage options from most to least suitable are an event store, a document database that accepts heterogeneous documents, and a relational database. Relational event tables need headers (entity id, timestamp, event type) and a payload column for the serialized event, the headers support retrieving one entity's history in order and filtering it by time, and an existing relational store avoids extra operational infrastructure when only part of a system uses event sourcing.

## [03]-[STATE]

State is an immutable snapshot derived for one purpose, and it is not the persisted source of truth. The command side needs only enough state to decide whether a command is allowed (status, code, balance, limit, not the full transaction list), the query side needs read models shaped for each view, and analytics use other projections, each answers an independent question. The snapshot exposes read-only values and transformation methods that return new instances, and business rules belong in command validation rather than in the snapshot methods:

```csharp
[SmartEnum]
internal sealed partial class Status {
    public static readonly Status Requested = new(acceptsDebit: false);
    public static readonly Status Active = new(acceptsDebit: true);
    public static readonly Status Frozen = new(acceptsDebit: false);

    public bool AcceptsDebit { get; }
}

internal sealed record Snapshot(Status Status, string Code, decimal Balance, decimal Limit) {
    public Snapshot Credit(decimal amount) => this with { Balance = Balance + amount };
    public Snapshot Debit(decimal amount) => this with { Balance = Balance - amount };
}
```

## [04]-[TRANSITIONS]

Transitions after creation are pure functions `Snapshot -> Event -> Snapshot`, and creation is the special case `Created -> Snapshot` with no prior state that can establish initial values (a new entry starts active). The transition selects the event case through `Switch` and returns a new snapshot, and one transition function serves both the live occurrence and the replay, a duplicate implementation risks a live state that history cannot reconstruct. Replayed creation events leave an existing snapshot unchanged, and a new case fails every `Switch` to compile until it gains an arm:

```csharp
internal static partial class Entry {
    public static Snapshot Create(Event.Created created) => new(Status.Active, created.Code, 0m, created.Limit);
    public static Snapshot Apply(Snapshot snapshot, Event evt) =>
        evt.Switch(
            snapshot,
            created: static (s, _) => s,
            credited: static (s, e) => s.Credit(e.Amount),
            debited: static (s, e) => s.Debit(e.Amount),
            frozen: static (s, _) => s with { Status = Status.Frozen });
}
```

## [05]-[RECONSTRUCTION]

History is retrieved in occurrence order, an empty history means no entity is recorded, and reconstruction returns an optional snapshot rather than a default entity. `Head` on a `Seq<Event>` is the `Option<Event>` that separates a nonexistent entity from a replayable history, `Bind` keeps only a `Created` head, and `Fold` over `Tail` applies the transition function:

```csharp
internal static partial class Entry {
    public static Option<Snapshot> Rebuild(Seq<Event> history) =>
        history.Head
            .Bind(static head => head is Event.Created created ? Some(created) : Option<Event.Created>.None)
            .Map(created => history.Tail.Fold(Create(created), Apply));
}
```

Snapshots at a past time come from the same computation after excluding later events, with each event's time value as the boundary.

## [06]-[COMMANDS]

Event sourcing separates the command flow from the query flow:

```text
command -> validate -> derive event -> persist and publish
                                      |
                                      v
events  -> fold, map, filter -> projection or view model -> query response
```

Commands are imperative requests (`Debit`) that can be invalid, ignored, or interrupted before completion, and a command and its event can share fields while the conversion adds or derives values. Command handling validates the command's general form, loads the entity's snapshot and validates the requested transition against it, and converts a valid command into an event that it persists and publishes. Checks over the loaded snapshot are independent and combine under tuple `Apply` to report both rejections, the transition returns its event beside the derived snapshot:

```csharp
internal sealed record Debit(Guid EntryId, decimal Amount, string Target) {
    public Event ToEvent() => new Event.Debited(EntryId, Amount, Target);
}

internal static partial class Entry {
    public static Fin<(Event Event, Snapshot Snapshot)> Debit(Snapshot snapshot, Debit command) =>
        (Fault.Unless(snapshot.Status.AcceptsDebit, Reason.Invalid, snapshot.Status), Fault.Unless(snapshot.Balance - command.Amount >= snapshot.Limit, Reason.Invalid, (snapshot.Balance, command.Amount)))
            .Apply((_, _) => command.ToEvent())
            .As()
            .Map(evt => (Event: evt, Snapshot: Apply(snapshot, evt)));
}
```

Loading history returns `IO<Seq<Event>>`, saving an event returns `IO<Unit>`, and the handler composes them in one query over `IO`, the expected rejection enters the `IO` error channel through `IO.lift(Fin<A>)` beside the failures of loading and saving, `RunSafe` at the host returns one `Fin` and one `Match` reads both outcomes:

```csharp
internal static class Commands {
    public static IO<(Event Event, Snapshot Snapshot)> Handle(Func<Guid, IO<Seq<Event>>> load, Func<Event, IO<Unit>> save, Debit command) =>
        from _ in IO.lift(Fault.Unless(command.Amount > 0m, Reason.Invalid, command.Amount))
        from history in load(command.EntryId)
        from snapshot in IO.lift(Entry.Rebuild(history).ToFin(Fault.Of(Reason.Missing, command.EntryId)))
        from result in IO.lift(Entry.Debit(snapshot, command))
        from __ in save(result.Event)
        select result;
}
```

Accepted events can trigger subscribers (external transfers, derived calculations, notifications, projection updates), and persisting the event and publishing it to them must behave atomically, saving and then crashing before subscribers see it leaves the system inconsistent. The guarantee depends on the storage and messaging infrastructure, durable subscriptions can use the event store as the event stream with at-least-once delivery, and the handler then only saves the event. Prefer one resulting event per command, and let downstream handlers translate it into further events for the same or other entities. Command-side handlers perform follow-up actions and can emit further events, and query-side handlers update read models. Rules that depend on the snapshot observed before the event is created need one process per entity that serializes its commands, with persistence inside that process.

## [07]-[QUERIES]

Users consume view models shaped for their needs, not raw event logs or the command-side snapshot, and the query side derives each view from history: `Fold` computes totals and balances, `Map` converts relevant events into view data, `Choose` with an `Option` result converts matching events and omits the rest, and time filters select the history for a period or a point in time. For a statement, fold the events before the period for the opening balance, fold through the period for the closing balance, and convert only the transaction events into rows:

```csharp
internal sealed record Row(string Description, decimal Amount);

internal static class Queries {
    public static Seq<Row> Rows(Seq<Event> history) =>
        history.Choose(static evt => evt.Switch<Option<Row>>(
            created: static _ => Option<Row>.None,
            credited: static e => Some(new Row(nameof(Event.Credited), e.Amount)),
            debited: static e => Some(new Row(e.Target, -e.Amount)),
            frozen: static _ => Option<Row>.None));
    public static decimal Total(Seq<Row> rows) => rows.Fold(0m, static (total, row) => total + row.Amount);
}
```

As history grows, replaying it for every query becomes expensive, the query side subscribes to new events and maintains cached projections incrementally, publishes changed views to connected clients where that is wanted, or uses a dedicated query database shaped for filtering, and the system rebuilds every projection from the event history, which remains the source of truth. Command and query concerns can stay separate inside one application or deploy and scale independently, query load benefits from more instances, and command processing can need tighter coordination of writes.

## [08]-[FIT]

Choose event sourcing when events are meaningful business occurrences rather than renamed CRUD operations, events drive more than one consequence, commands and the views users consume have different shapes, and reconstructing how and why an entity evolved is central (an auction, where bids and closure are occurrences and clients submit single actions while consuming item details, bid histories, and purchase lists). Prefer valid-time storage when attributes and their validity intervals are the principal concepts (product administration that records creation, retirement, and modification and needs a temporal history of facts).
