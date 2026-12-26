# [JAVASCRIPT]

Derive a program from the answers callers need, the information each answer requires and the work each caller must observe. Use [JavaScript](../javascript/JavaScript.md) for evaluation semantics, module layout and host capabilities.

## [01]-[REPRESENTATION]

Start with inputs an operation must distinguish. An occupancy report distinguishes calendars by their load over time. Cancellation also distinguishes the identity of each reservation. Keep a reservation as `{ id, resource, start, end, units }` for cancellation. Project it to a positive change at arrival and an equal negative change at departure for occupancy. Each reservation occupies `units` on the half-open interval `[start, end)`. Acquisition and release now share one operation, addition at a tick.

```js
const changes = ({ start, end, units }) => [[start, units], [end, -units]];

const timeline = reservations => Array.from(
    Map.groupBy(Iterator.from(reservations).flatMap(changes), ([at]) => at),
    ([at, group]) => [at, group.reduce((net, [, delta]) => net + delta, 0)],
).sort(([left], [right]) => left - right);
```

Pass one resource's reservations in one clock and unit. Reservations of 3 over `[1, 4)` and 5 over `[4, 6)` produce `[[1, 3], [4, 2], [6, -5]]`. At tick 4 both reservations change occupancy together. Processing acquisition ahead of release invents a peak of 8. Coalescing endpoints encodes simultaneity before any consumer computes a peak. A zero change still identifies an observed tick. Retain it when time is part of the answer. Sorting uses the array allocated by `Array.from` before it reaches any other caller.

When a projection discards information, name its remaining capabilities. A timeline answers occupancy and cannot recover which reservation ended. Use a record for facts that coexist, an ordered sequence for precedence, a set for identity membership and a map for one value per identity. Use distinct constructions when outcomes carry different evidence. A caller that runs a configured operation can receive its callable directly. A caller that persists, compares or presents the choice needs its data.

| [INDEX] | [QUESTION]                    | [REPRESENTATION]          | [OPERATION]   |
| :-----: | :---------------------------- | :------------------------ | :------------ |
|  [01]   | Which reservation changed     | Record by reservation ID  | Lookup        |
|  [02]   | What changed at one tick      | Signed contributions      | Sum           |
|  [03]   | What changes must apply       | Current and desired sets  | Difference    |
|  [04]   | What fits a user's preference | Ordered candidates        | First witness |
|  [05]   | What one resource costs       | Tariff terms or operation | Evaluate      |

## [02]-[CHOICE]

List what varies across existing paths. Share the operation when dates, bounds or rates alone vary. Bind an actual operation when the formulas differ. Decode a wire identity where it first has domain meaning, then carry the resulting value or callable. Text keys earn a place when they name identities in the domain or protocol. An operation selected from an invented label at every call adds another agreement for callers to maintain.

Intersection length takes the greater start and lesser end. Their difference is positive exactly when the intervals overlap in time. Clamping at zero handles disjoint and touching bounds. Tier pricing can apply the same operation to quantity by representing a purchase as `[0, quantity)`.

```js
const overlap = (left, right) =>
    Math.max(0, Math.min(left.end, right.end) - Math.max(left.start, right.start));

const chargeFrom = schedule => reservation => schedule.values()
    .map(tier => overlap(reservation, tier) * reservation.units * tier.rate)
    .reduce((total, charge) => total + charge, 0);
```

Each tariff row assigns cents per unit per tick over a half-open interval. Disjoint rows for a resource share one operation. Uncovered ticks in a known schedule are exempt. A flat tariff has one row covering its effective interval. Use integer ticks, quantities and rates with safe integer bounds on products and totals for exact cents. A different billing formula can provide another operation from reservation to cents. Bind the rule once at the lifetime of the schedule.

Normalize preference separately from eligibility. For a first feasible resource, preserve the caller's order and find a witness. Weighting unrelated preferences into one score silently defines trade-offs. Use a ranking with an explicit tie order when the caller requests best score. Use union or difference when every member contributes to the answer. Boolean results belong to predicates over actual domain facts. A Boolean-indexed array of thunks or a filter that ignores its item preserves the selection mechanics without expressing the rule.

## [03]-[INDEXED_JOINS]

State correspondence and multiplicity before choosing a traversal. To quote each reservation from an unordered tariff table, build an index by resource and resolve the reservation against its bucket. Building from grouped rows preserves every tier. A map built directly from `[resource, tier]` pairs retains one tier per resource.

```js
const pricesByResource = rows => new Map(Map.groupBy(rows, row => row.resource)
    .entries()
    .map(([resource, schedule]) => [resource, chargeFrom(schedule)]));

const quoteReservations = (reservations, prices) => Iterator.from(reservations)
    .map(reservation => ({
        id: reservation.id,
        cents: prices.get(reservation.resource)?.(reservation),
    }));
```

Each input reservation yields one output in reservation order. A missing tariff gives `undefined`, while a known tariff can give zero. Use zero or more matching pairs per reservation for an inner join when consumers need individual tier contributions. For a join between ordered sources, a merge can advance by identity and retain only equal-key runs. A many-to-many join still does work proportional to emitted pairs. Positional pairing requires correspondence from the producer, even when both inputs have equal lengths.

Repeatedly scanning `m` tariff rows for each of `n` reservations inspects `m × n` rows. Grouping pays for one tariff traversal and retains its rows. Each quote then performs a keyed probe and traverses only the selected bucket. Sort disjoint tiers by start time when a large bucket benefits from locating overlapping rows, or reread an ordered database index when the table exceeds memory. Build an index at the lifetime of its source data. Publish a replacement index with the revision it describes. Use device or resource objects as keys when object identity is meaningful. Independently allocated objects with equal fields require a shared canonical identity or an index by those fields.

## [04]-[ALGEBRA]

Derive a summary by asking which information a neighbor would need to answer the same question. A span's peak from zero cannot describe its effect on the next span. Preserve the final change `delta` and the largest prefix sum `peak`, including the empty prefix. Every prefix of adjacent spans ends in the left span or reaches the right span after consuming the entire left span.

```js
const followedBy = (left, right) => ({
    delta: left.delta + right.delta,
    peak: Math.max(left.peak, left.delta + right.peak),
});

const summarize = deltas => Iterator.from(deltas)
    .map(delta => ({ delta, peak: Math.max(0, delta) }))
    .reduce(followedBy, { delta: 0, peak: 0 });
```

For the sequence `+3 | +2, −5`, the summaries `(3, 3)` and `(−3, 2)` combine to `(0, 5)`. Taking the larger local peak gives 3. Summing local peaks also fails, as shown by `+3, −2 | +4`, which reaches 5. A valid summary has `peak ≥ max(0, delta)`, making `(0, 0)` an identity on either side. Either grouping of spans `a`, `b` and `c` sums their changes and takes the largest of `a.peak`, `a.delta + b.peak` and `a.delta + b.delta + c.peak`. Associativity permits independent summaries of adjacent blocks. Exchanging `+5, −5` with `−5, +5` changes peak and preserves total.

| [INDEX] | [LAW]         | [OPERATION]               | [PERMITTED_CHANGE]               |
| :-----: | :------------ | :------------------------ | :------------------------------- |
|  [01]   | Identity      | Join with an empty span   | Omit an empty block              |
|  [02]   | Associativity | Join span summaries       | Regroup contiguous blocks        |
|  [03]   | Commutativity | Sum contributions at tick | Reorder one tick's contributions |
|  [04]   | Idempotence   | Union reservation IDs     | Collapse replayed identities     |
|  [05]   | Inverse       | Add signed contributions  | Remove a known contribution      |

Coalesce a tick shared across partition boundaries before combining span summaries. Deduplicate replays at reservation identity before expanding endpoints. Replayed endpoints still change a sum. Resolve conflicting contents under one ID at the source that owns revision or precedence.

Use nonnegative safe integer ticks, positive safe integer quantities and a safe sum across one resource for exact arithmetic in the occupancy example. Each intermediate signed sum stays within the bound. For larger exact quantities use bigint values, a bigint zero and an ordering operation over bigint. Binary64 addition can change under regrouping. `Math.sumPrecise([1e20, 1, -1e20])` yields 1, while rounding `1e20 + 1` before adding `-1e20` yields 0. Choose the error contract before partitioning measurements. A final accurate sum of original terms and a sum of rounded subtotals have different information. [Precise summation](https://tc39.es/ecma262/2026/#sec-math.sumprecise)

## [05]-[QUERIES]

Peak on `[start, end)` requires occupancy at `start` and the largest interior excursion. Include changes at `start` in the opening balance and exclude changes at `end`. The empty prefix preserves the opening peak when every interior change decreases occupancy.

```js
const peakDuring = (events, { start, end }) => {
    const opening = events.values()
        .filter(([at]) => at <= start)
        .reduce((total, [, delta]) => total + delta, 0);
    const interior = events.values()
        .filter(([at]) => start < at && at < end)
        .map(([, delta]) => delta);
    return opening + summarize(interior).peak;
};
```

Pass a reusable, coalesced and chronologically sorted array and a nonempty interval. Each fold gets a fresh cursor over the same snapshot. For a cold query from raw reservations, sum opening contributions directly and group and sort interior endpoints only. For repeated queries, store sorted ticks and cumulative occupancy. Locate the first tick greater than `start` and the first tick at least `end`. A segment tree built over ordered span summaries answers the interior range in logarithmic time, with linear construction after sorting. A prefix sum supports subtraction for totals. Prefix maxima lack an inverse.

Demand can change what the representation needs to retain. A maximum consumes every relevant term, while a first feasible resource stops at a witness. Exact occupancy at a tick needs every active reservation's contribution. Feasibility at that tick can eliminate a resource once a partial total of positive contributions exceeds available capacity. A globally ranked shortlist needs all scores unless its producer supplies an order or bound.

## [06]-[COMPOSITION]

Compose operations at the point their contracts meet. Arguments that arrive together can share one call. A closure fits a dependency chosen before the subject, reused by many subjects or acquired at a distinct lifetime. Bind an entire schedule once per revision and the requested quantity once per quote. Destructuring scalar settings during construction captures their values. Capturing a reference can observe later writes through that reference.

Prefer one directly usable export per library file. Derive its signature from the work callers need. Flat pricing and time-varying pricing can both supply schedule rows to `chargeFrom` because both price by intersected duration. Both remain available through one concept and one implementation. Billing by a different formula can supply its own `price` to `quoteWith`. Count each public choice the caller has to assemble, wherever it lives. Name the invariant every provider can satisfy and express the variation as input. Keep its implementation and private steps together.

```js
const quoteWith = ({ price, tax, currency }) => reservation => {
    const subtotal = price(reservation);
    return { subtotal, total: subtotal + tax(subtotal), currency };
};
```

`price` returns the subtotal `tax` needs. Sharing a named intermediate pays for pricing once and keeps it in the output. Use direct composition when one output supplies the next input. Use a record when downstream steps share more than one value. Supply a higher-order operation when a caller can choose the projection, policy or resource consumer independently. A wrapper with the same inputs, output, effects and lifetime as its callee adds one more call to follow.

Partial operations need a contract of their own. Use `undefined` for a missing witness when elements are records. When a map permits a stored `undefined`, a lookup returning `undefined` can mean absence or a stored value. Use `Map.has` to distinguish those outcomes or store a record as the value. Give unknown occupancy its own outcome. Reserve an identity value for known empty input.

```js
const readingLine = /^(?<channel>[0-9]+)\t(?<value>-?[0-9]+(?:\.[0-9]+)?)$/u;

const parseRecords = records => Array.from(records, ({ line, text }) => ({
    line,
    text,
    fields: readingLine.exec(text)?.groups,
}));
```

Each `text` is one line without its terminator. The parser interprets syntax and retains original evidence. Its fields remain text until numeric conversion can apply the unit and range contract. A complete import report can retain every occurrence and its location. A consumer seeking only a witness can choose a lazy projection. When failure prevents downstream work, compose the next operation only with a successful value. Use separate error values when callers have distinct recovery choices. Translate throws where the owner can add context and retain the original cause.

## [07]-[CURSORS]

Treat traversal as a capability with demand and ownership. A factory can open the same immutable snapshot twice. A cursor holds progress and shares it between consumers. Keep the factory when each caller needs a fresh traversal. Store a collected value when callers need exactly the same observation and replaying acquisition would read new data.

```js
const firstAvailable = (preferred, at, units) => Iterator.from(preferred)
    .map(resource => ({
        resource,
        free: resource.capacity - Iterator.from(resource.reservations)
            .filter(({ start, end }) => start <= at && at < end)
            .reduce((used, reservation) => used + reservation.units, 0),
    }))
    .find(({ free }) => free >= units);
```

Resources arrive in preference order. Each visited calendar needs a complete contribution sum for the exact free capacity returned with the witness. A later call starts fresh only when the caller supplies a new cursor or a replayable iterable for both levels. Move a costly projection past a filter when the predicate uses original fields and callers permit omitted effects or failures. Moving `take` across a filter changes whether a limit counts arrivals or matches.

| [INDEX] | [DEMAND]                  | [OPERATION]             | [CONSUMPTION]                     |
| :-----: | :------------------------ | :---------------------- | :-------------------------------- |
|  [01]   | One result per item       | `map`                   | One input per result              |
|  [02]   | Ordered eligible items    | `filter`                | Pull through the next match       |
|  [03]   | Zero or more per item     | `flatMap`               | Pull inner sources in order       |
|  [04]   | First witness or decision | `find`, `some`, `every` | Stop on decisive evidence         |
|  [05]   | Final summary             | `reduce`                | Consume all contributions         |
|  [06]   | All members by identity   | `Map.groupBy`           | Retain every grouped member       |
|  [07]   | One value per identity    | `new Map(entries)`      | Retain one value per distinct key |

Give a resource-backed cursor one owner. Put acquisition in the traversal's deferred body and pair it with release at that scope. Use a terminal operation that closes on early completion or explicitly close a manually abandoned cursor. A stream ordered by tick can publish a coalesced tick after reading past it. An out-of-order stream needs a watermark, a bound on lateness or a correction protocol. Pull controls demand. The producer controls completeness.

## [08]-[EFFECTS]

Draw dependencies from the data a step consumes. An operation consuming an earlier result must wait for it. Operations sharing only an already available input can overlap when their effects permit it. Keep one callable per operation until the runner owns its start.

```js
const inspectWith = ({ loadReservation, loadCalendar, loadTariff }) => async (id, signal) => {
    const reservation = await loadReservation(id, signal);
    const { resource, start, end } = reservation;
    const [calendar, schedule] = await Promise.all([
        Promise.try(loadCalendar, resource, { start, end, signal }),
        Promise.try(loadTariff, resource, { start, end, signal }),
    ]);
    return {
        peak: peakDuring(timeline(calendar), reservation),
        cents: chargeFrom(schedule)(reservation),
    };
};
```

Calendar and tariff loads both need the reservation's resource and interval. Each returns the corresponding calendar or applicable tariff rows. The calendar includes reservations that started earlier and overlap the period. Both operations start after the reservation loads. When their latency overlaps, ideal wait after that point approaches the slower load's latency. Consecutive awaits sum the waits. Give both loads a common snapshot or revision when the resulting report requires a consistent observation. Concurrency alone supplies no snapshot guarantee. Promise rejection ends the join's wait while active work can continue. Pass a signal through the owners that observe it. Preserve independent outcomes when one unavailable answer must leave another available.

Borrowed resources must remain acquired until every dependent operation settles. A scope-taking function hands a resource to a consumer and awaits its result before disposing. Close over durable configuration when returning a callable. Copy a borrowed value or transfer ownership when returning data that outlives the scope. Use a bounded scheduler for a large independent collection. Batching bounds admission and adds a barrier after every group. Fixed partitions avoid repeated barriers and can become imbalanced. Dynamic scheduling frees the next slot on completion and needs a queue owner, a cancellation policy and a bound on buffered results.

Keep decisions outside effect runners. Replacing subscriptions derives additions and removals from one observation.

```js
const reconcile = (current, desired) => ({
    subscribe: desired.difference(current),
    unsubscribe: current.difference(desired),
});

const replaceSubscriptions = async (store, desired) => {
    const { revision, subscriptions } = await store.snapshot();
    return store.commit(revision, reconcile(subscriptions, desired));
};
```

Commit compares the observed revision and applies both changes atomically. A conflict needs a fresh observation and a newly derived plan. A timeout after an uncertain commit needs an operation identity or another observation under the store's protocol. Reconciliation after a successful commit yields empty changes. Replaying old effects depends on the receiver's idempotence. A set key must denote the complete subscription identity. Use a map when a retained key has parameters that can also change.

### [08.1]-[ADMISSION]

Keep scheduling decisions separate from result order. For independent, finite inputs, a shared synchronous cursor can assign the next available item to the first available worker. Give each item its original index before starting work.

```js
const collectWith = async (items, width, work) => {
    const pending = items.entries();
    const consume = () => Array.fromAsync(
        pending,
        async ([index, item]) => [index, await Promise.try(work, item)],
    );
    const partitions = await Promise.all(Array.from({ length: Math.min(width, items.length) }, consume));
    const byIndex = new Map(partitions.flat());
    return Array.from(items.keys(), index => byIndex.get(index));
};
```

Here `items` is a stable dense array and `width` is a positive safe integer. Each pull advances one array iterator synchronously on one agent. Each worker awaits its own projection before pulling again. A slow first item leaves the other workers free to continue. Completion order changes the partitions and preserves the returned order. The partitions, index and answer occupy linear space. For large outputs, stream completed entries to a keyed consumer or bound how far work can advance beyond a pending prefix.

Use this form for independent work whose remaining inputs may keep running after a failure. Rejection releases the caller while other workers can still consume the cursor. For a complete report, have each operation return an outcome, await all workers and attach the original index to failures too. For shared borrowed resources, stop admission, signal cancellation and await every worker before releasing the resources.

## [09]-[COST]

Count work at the terminal operation and over the intended lifetime. For `n` reservations and `k` distinct ticks, the timeline reads `2n` endpoints, retains them in buckets and orders `k` pairs. A source with aggregate-by-key can send one delta per distinct tick. An ordered source can coalesce each run before passing it downstream. A group index saves repeated scans but keeps its contents reachable.

Copying a growing record or array every fold step produces quadratic copying. Use a native builder or a construction algorithm that owns its storage until it returns a result. A compact aggregate can replace intermediate records when the combine law, numeric bounds and observation order permit it. Fusing lazy projections saves adapter calls when callbacks preserve index and error behavior. Fusing eager traversals can change which callback runs before another fails.

Measure the consuming operation on its deployed engine. Include early, late and absent witnesses, realistic bucket sizes and the memory retained after a partial read. Separate cold startup from steady-state work. A native collection operation can express a simpler program and still take time proportional to every item it consumes.
