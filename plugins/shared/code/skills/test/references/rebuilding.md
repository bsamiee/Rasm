# [REBUILDING]

Rebuilding acts on existing verdicts and carries the suite's independently specified behavior through the change.

## [01]-[SCOPE]

Find the decisions the affected cases distinguish. Carry each required outcome to its replacement before removing a test. Keep sound tests whose interfaces and requirements still apply. Add cases for uncovered behavior when the task calls for them.

## [02]-[DELETION]

Remove fixtures, snapshots, doubles, settings, and dependencies once their last use goes. Trace shared infrastructure through runner discovery, manifests, and deployment configuration. Preserve public capabilities and production behavior even when a retired test was their only local caller.

Leave facts guaranteed by the compiler or an existing rule to that owner. Exercise decisions made on top of a dependency through the caller's interface.

## [03]-[REPLACEMENT]

Derive a replacement from the behavior source. Where the expectation is independent, repair the faulty setup or assertion. Merge only cases that distinguish the same failures. Keep recorded behavior labeled as characterization until its contract is established.

| [INDEX] | [FOUND]                                           | [REBUILD]                                                                      |
| :-----: | :------------------------------------------------ | :----------------------------------------------------------------------------- |
|  [01]   | Expected value from a production helper           | Literal worked by hand, or a published value at its published precision        |
|  [02]   | Own encoder feeding own decoder                   | Bytes another program wrote, and own bytes read by another program             |
|  [03]   | Joined booleans, count, or `contains`             | Whole value or exact list compared once                                        |
|  [04]   | Greater-than where a law is claimed               | Input simple enough to solve by hand, its exact ratio or area asserted         |
|  [05]   | Bound on work a worse algorithm meets             | Input on which the ruled-out algorithm exceeds the bound                       |
|  [06]   | Difference asserted alone                         | Show the specified change and what must stay unchanged                         |
|  [07]   | Symmetric law as sole oracle of a published rule  | Reference pair from its publication beside the law                             |
|  [08]   | Refusals alone                                    | One real success per operation, then refusals each naming the field refused    |
|  [09]   | Guard tested by its refusal alone                 | Assert the specific refusal and the protected state or effect                  |
|  [10]   | Silence read at one instant                       | Event that must follow sent after it, and the first one received is that event |
|  [11]   | Casts through internal types to read one field    | Outcome a user meets (rendered pixel, spoken label, sent bytes)                |
|  [12]   | Generated program matched as text                 | Program run on an input for each branch, its outcome asserted                  |
|  [13]   | Epsilon raised by trial                           | Propagate the stated input and arithmetic precision through the operation      |
|  [14]   | Tour of members, or faults set and undone in turn | One test per behavior over a fixture sharing its costly host                   |
|  [15]   | Table value picking action or assertion           | One table per action, each row stating its expected value                      |
|  [16]   | Race hoped for by repetition                      | Each side signals, then waits for the other, so one interleaving is left       |
|  [17]   | Whole command line pinned                         | Tool asked what its command resolves to, or the run's outcome asserted         |

External input fixes the unit of a timestamp. An encoder and decoder that both mistake seconds for milliseconds can still round-trip a value. The sender's documented example exposes the error.

```python
def test_reads_sent_as_unix_seconds():
    assert decode(b'{"sent": 1700000000}').sent == datetime(2023, 11, 14, 22, 13, 20, tzinfo=UTC)
```

## [04]-[STAND_INS]

Use the runner, platform, or real peer for the behavior it can supply. Keep a double for conditions that need precise control. When a double and a peer disagree, compare the inputs, settings, and outcomes with the contract before changing either side.

| [INDEX] | [FOUND]                                            | [REBUILD]                                                                        |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Port picked, released, then handed to a server     | Server binds port 0, reports its address, and signals readiness                  |
|  [02]   | Teardown scanning the machine for processes        | Process group or container the fixture made, each survivor failing the test      |
|  [03]   | Control server passing a container between workers | Container's id and address handed over as data, each worker attaching            |
|  [04]   | Engine started per test despite independent state | Share the engine when namespaces isolate every resource a test changes          |
|  [05]   | Test changing a whole server                       | Server of its own, as a namespace leaves roles, settings, and replication shared |
|  [06]   | Deadline typed in each suite                       | Event awaited, a deadline naming what never came kept for other processes        |
|  [07]   | Sleep past a timeout                               | Fake clock: nothing one unit before the deadline, outcome at it                  |
|  [08]   | Stub executable accepting any argument             | Wrapper that records its call and runs the real tool                             |
|  [09]   | Report format typed from memory                    | File the real tool wrote, kept with the command that wrote it                    |
|  [10]   | Program held in a string                           | Source file its compiler and linter read, taking what varied as an argument      |
|  [11]   | Inherited environment, whole or minus a list       | Empty environment with named variables added, home and temporary folder its own  |
|  [12]   | Expected value chosen by platform                  | Platform passed in as a value, one row per side, every host running each         |
|  [13]   | Missing tool or device skipped in a test body      | Requirement declared to the runner, absence failing each run that selects it     |
|  [14]   | Machine's font, layout, or inventory               | Bundled file, or an item the test registers and removes                          |
|  [15]   | Uncontrolled network dependency                    | Explicit fixture owning the peer, address, and lifetime                          |

## [05]-[SUPPORT]

Design support around the calls its readers need. Pass varying inputs as values and let the fixture own resource setup, readiness, and release. Keep expected results visible in each case. Change readers together when that interface changes.

| [INDEX] | [FOUND]                                 | [REBUILD]                                                                                      |
| :-----: | :-------------------------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | Type or interface that refuses nothing  | Deleted, readers taking production's type, or construction refusing what its name rules out    |
|  [02]   | Loose functions held in one object      | Each exported by name from its subject's module, those sharing a resource becoming one fixture |
|  [03]   | Overload, mode, or function per variant | One function taking as a value what its variants differ by                                     |
|  [04]   | Guard, clamp, or default on bad input   | Narrower parameter type, guard deleted, so a wrong caller fails at its own line                |
|  [05]   | Wrapper around a runner member          | Member called in the test, its options set once in the runner's configuration                  |
|  [06]   | Copies of one builder or fake           | One builder, each difference an input, a fault in one copy, or a separate fixture              |
|  [07]   | Expected value or threshold in a helper | Literal in the case asserting it                                                               |
|  [08]   | Assertion callers repeat                | Domain matcher with explicit expectations and a failure attributed to the calling test         |
|  [09]   | Work at module load                     | Fixture, so failure names the tests needing it                                                 |
|  [10]   | Failure injected at a seam now removed  | Same failure given to the decision's new owner, as a fix loses its test with the seam          |

Variants differ by the events behind them, and one builder takes those events through production's own transition:

```python
def paid_order(store: Store) -> Order: ...
def cancelled_order(store: Store, reason: str) -> Order: ...


def order(store: Store, *events: Event) -> Order:
    return reduce(store.apply, events, store.place(sku="A-7", quantity=3))
```

`order(store, Paid(card), Cancelled("stock"))` reaches a state the first 2 functions cannot, and no field is set by hand.

Place support with its narrowest group of readers. Share a fixture across projects through an explicit package dependency when those projects use the same contract.

Fixture lifetimes:
- Value returned is all a test reads, with cleanup registered as soon as its resource exists
- Cleanup runs newest first through every step, and reports each failure beside the test's own
- State is reached through calls production offers, as a field set by hand describes a state no user meets
- Folder, environment, and clock are passed to code under test, the process keeping its own
- Attribute leaked tasks, handles, and child processes to the fixture that acquired them
- Data shared across languages is one file beside its producer, read by each side

## [06]-[FORMS]

Choose the form that shares mechanics while keeping the input and expected outcome visible.

| [INDEX] | [REPETITION]                  | [FORM]                                     | [CONDITION]                         |
| :-----: | :---------------------------- | :----------------------------------------- | :---------------------------------- |
|  [01]   | Tests alike except for data   | Table or parameterized test                | Rows share action and assertion     |
|  [02]   | Rows following a rule         | Property                                   | One sentence states its rule        |
|  [03]   | Construction of valid objects | Builder with defaults                      | No default decides an outcome       |
|  [04]   | Environment setup             | Runner's fixture, lifecycle, or fake clock | Fixture returns a value             |
|  [05]   | Assertions on one concept     | Domain assertion or matcher                | Message names concept or law broken |
|  [06]   | Same cases for each backend   | One case set taking its backend            | Backends promise the same contract  |

## [07]-[PLACES]

Group cases by the behavior they exercise. Keep a journey intact when its outcome depends on multiple modules.
- Regression cases join the suite of the behavior they guard, and the fault's condition becomes the case name
- Rule shared by a family of members is tested once at its owner, each member keeping a case through its own connection
- Logic needing no host moves to a portable suite, and the host's suite keeps what calls the host
- Snapshots, fixtures, include patterns, and pipeline filters move with their suite, as a pattern left behind drops it from every run
- Preserve discovery across moves. A missing case in runner results can indicate a stale filter

## [08]-[REFACTORING]

Keep expectations fixed through a behavior-preserving change. When a test fails, determine whether production behavior changed or the assertion observed an implementation detail. Carry independent expectations through a deliberately changed interface and revise them only when the behavior source changes. Use the deliberate fault guidance in `code:test` when the task specifically asks which faults the refactored suite detects.

- Use `code:rebuild` for production rebuilds
