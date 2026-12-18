# [REBUILDING]

Verdicts become edits in an order where each step rests on the one before, and a trusted case then drives changes to the code it measures.

## [01]-[ORDER]

1. Delete: take out cases and harness code in a change of their own, as each case left raises the evidence every other one needs
2. Move: hand counts and growth promises to tests, their cases and records leaving in the same change
3. Harness: build one case model, one comparison, and its controls, and pass one build against itself before any case arrives
4. Pilot: carry the longest wait through whole (real input, independent check, metric, record) until its planted edit turns it red
5. Port: bring each remaining case over with its expected cost and growth written down before its first run
6. Read: treat a first reading that departs from its expectation as a defect in code or case, and fix it there
7. Record: store counts after those fixes, as a record taken earlier makes the defect normal
8. Retire: run old and new suites together once, explain each disagreement, and delete the old one whole

## [02]-[DELETION]

Cases leave with everything that served them alone, found by searching for the case id and each symbol it read:
- Inputs: corpora, generators, and captured files
- Records: rows, limits, and report columns keyed by the case
- Code: helpers, harness options, metrics, and reporters, and tests of those helpers
- Product: exports, flags, and hooks opened for the benchmark, made private again, and rival forms kept as a thing to beat
- Runner: its configuration and package once no case uses it, with jobs and documents naming it
- Coverage: a deleted case whose event is real leaves a case over the request holding it

Plain slow forms move to a test as the reference an optimized form must equal.

## [03]-[WORKLOAD]

New inputs come from one real event, recorded where it enters the operation:
1. Capture: log sizes, key order, duplicates, hit share, and calls per event at the operation's entry, over the largest case users hold
2. Freeze: store the content itself where it is small and public, else generate from captured distributions, the capture's origin beside it
3. Shrink: halve a reported slow input and keep the half with cost per item still high, until no half stays slow
4. Worst: add the regime its algorithm handles worst (sorted, all equal, deeply nested, colliding keys, match at the last byte)
5. Split: write one regime per branch the capture shows taken, each with its share of calls
6. Derive: compute the expected answer from how the input was built, before the operation sees it

Operation kind decides the check:

| [INDEX] | [OPERATION]      | [CHECK]                                                                |
| :-----: | :--------------- | :--------------------------------------------------------------------- |
|  [01]   | Sort, group      | Neighbors in order, items digested alike before and after in any order |
|  [02]   | Search, index    | Ids a plain scan of the same rows finds                                |
|  [03]   | Encode, compress | Another program's decoder, with a bound on size                        |
|  [04]   | Parse            | Node counts the generator placed, and source positions spanning input  |
|  [05]   | Cache            | Uncached answer, with hits counted                                     |
|  [06]   | Geometry, layout | Area, length, or count its formula gives                               |
|  [07]   | Numeric kernel   | Closed-form value, or higher precision, within an error bound          |
|  [08]   | Render           | Computed image within its format's precision                           |
|  [09]   | Storage, sync    | State read back by a new process                                       |

## [04]-[COUNTS]

Moved counts keep what made them useful and lose the runner:
- Seam: count through a value the code already takes (comparator, hasher, statement log, process runner, allocator)
- Bound: state the number its algorithm gives at each size, in place of the number the old record held
- Input: carry the regime that exposed the fault, at sizes where the wrong order passes the bound
- Remainder: keep a time case beside the test where an event also waits on the operation's constant cost

## [05]-[HARNESS]

Suites hold cases, and each policy has one owner whatever runner executes it, reached through few functions that each do a whole job:

| [INDEX] | [PART]     | [HOLDS]                                                                              |
| :-----: | :--------- | :----------------------------------------------------------------------------------- |
|  [01]   | Case       | Id, sizes, source of an input, subject of one call, operation, check, and work units |
|  [02]   | Driver     | Processes, order, warmup, batch, and decode of one runner's structured output        |
|  [03]   | Sample     | Case, metric, unit, build, round, position in its series, value                      |
|  [04]   | Comparison | Pairing, interval, correction, tolerance, and verdict over samples of any runner     |
|  [05]   | Report     | Verdict, shift with interval, smallest shift its rounds could see, and call sites    |

- Subject tells kinds of call apart: a pure operation takes one input again, a consuming one a fresh copy, a caching one distinct keys
- Drivers are a runner's own options with one decode, so a runner enters a tree as one driver and no suite changes
- Corrected harness faults void results taken through them, records included
- Every suite calling a rebuilt function changes in the same edit, as an old form kept beside it leaves both to maintain

| [INDEX] | [FOUND]                                                             | [REBUILD]                                                   |
| :-----: | :------------------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | Functions each suite calls in sequence (build, warm, time, check)   | One function from a case to its samples, sequence inside    |
|  [02]   | Overload, mode, or flag per runner, metric, regime, or kind of call | Difference read from a field of the case                    |
|  [03]   | Optional fields valid in some combinations alone                    | Field every case fills, or a union holding what each needs  |
|  [04]   | Guard for too few sizes, a missing check, or an empty series        | Signature requiring them, guard deleted                     |
|  [05]   | Interface beside the values it describes, checked by nothing        | Type every case is checked against where it is written      |
|  [06]   | Object collecting functions with no state between them              | Operation they are steps of, or each called from its module |

One record below holds pure, consuming, and caching calls alike, and its `sizes` refuses fewer than 4 where a case is written:

```python
@dataclass(frozen=True, slots=True, kw_only=True)
class Case[Source, Subject, Answer]:
    id: str
    unit: str
    sizes: tuple[int, int, int, int, *tuple[int, ...]]
    source: Callable[[int], Source]
    subject: Callable[[Source], Subject]
    run: Callable[[Subject], Answer]
    check: Callable[[Source, Subject, Answer], None]
```

Drivers time `run` alone, calling `subject` before the clock and `check` after it, so no suite writes a batch, a copy, or a clock read.

Samples in one table make the comparison one query for every language, here with the median as each process's observation:

```sql
FROM read_json('samples/*.json')
SELECT "case", metric, round,
    ln(median("value") FILTER (build = 'head') / median("value") FILTER (build = 'base')) AS ratio
GROUP BY ALL
ORDER BY ALL;
```

Builds missing from a round, and readings of zero, give a null or infinite `ratio`, which the comparison reads as invalid.

## [06]-[IMPROVEMENT]

Trusted cases change code in a loop, each turn testing one belief about where cost comes from:
1. Reproduce: run the event on its real input and take its cost with counts per request (calls, reads, queries, allocations)
2. Locate: profile busy cores and trace idle ones, with counts beside both, as a cheap step repeated leads no profile
3. Question: take the first row of the table below that holds, as each removes work the rows after it would only speed up
4. Predict: write the event gain expected, the operation's share bounding it
5. Change: edit one thing, and compare both builds with answers checked
6. Explain: a gain far from its prediction either way means another limit, found before a second change
7. Return: a step back to the event shows whether its user gains, and a change that moved nothing there is reverted
8. Keep: store the exposing input as a counting test where growth was wrong, as a case where constant cost was

| [INDEX] | [FOUND]                                                   | [REBUILD]                                                |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Result no reader uses, or a check of a fact already true  | Step deleted                                             |
|  [02]   | Answer computed again for the same input                  | Computed once where the input enters, passed down        |
|  [03]   | Scan for membership or a match inside a loop              | Index keyed by what the loop looks up                    |
|  [04]   | Request, query, spawn, or lock per item                   | One call over the batch                                  |
|  [05]   | Whole document rebuilt for a local edit                   | Work bounded by the changed part                         |
|  [06]   | Input walked once per output                              | One walk yielding every output                           |
|  [07]   | Conversion or copy between layers holding equal data      | One representation, views over it                        |
|  [08]   | Independent waits taken in turn                           | Waits started together under a stated limit              |
|  [09]   | Rare long stop inside quick calls (growth, flush, rehash) | Work split so each call's share is bounded               |
|  [10]   | Whole records loaded for one field, pointers followed     | Fields stored in the order their loop reads them         |
|  [11]   | Container grown step by step to a known size              | Capacity taken from the input                            |
|  [12]   | Inner step leading once every row above is settled        | Vector or specialized form, plain form as test reference |

- Runtime routines at the top of a profile (copy, allocate, hash, compare) are spent by their callers, found by grouping stacks at owned code
- Costs that should match and do not (one layer above another, one regime beside its sibling) locate a defect before any profile does
- Caches and indexes that read well can go unused, and a hit count shows it where a timing at small size does not
- Edits each worth less than clock noise need an exact count to accept or reject them one by one, after logic is right
- Specialized forms are compared again with their plain form on a new compiler, runtime, or processor, and go once they tie
- Steady cost over years proves no quality, and another implementation of the same job shows what is possible
