# [REBUILDING]

Rebuilding acts on verdicts already given, one kind of change per step, and leaves a suite catching every break it caught before that stood for a decision.

## [01]-[ORDER]

Steps run from what costs no detection to what adds some, each building on files the last one left:
1. Record: breaks the suite catches, as a list every later step is held to
2. Delete: tests that decide nothing, before anyone spends work on their form
3. Infrastructure: hand-written stand-ins replaced, as tests written on a stand-in inherit its faults
4. Support: rebuilt from its readers' calls, one owner per shared resource, answers returned to their cases
5. Place: suites split and moved with no edit to a test body
6. Replace: new test written from its source and seen red on its break, then the old one deleted
7. Form: repetition left once duplicates are gone raised to a table, property, or fixture
8. Fill: tests written for partitions left with none, by worth

Breaks caught before and missed after name partitions the rebuild dropped, which return from their source before the old test goes. Tests with the verdict Keep stay as written, as restyling a sound test risks its detection for no gain.

## [02]-[DELETION]

Deleting a test leaves behind what it alone kept alive, removed in the same change:
- Fixtures, snapshots, doubles, helpers, runner settings, and packages a deleted test alone read
- Production members, exports, and visibility opened for a test, with the parameter or flag that fed it
- Container images, services, and secrets declared for it in workspace and pipeline files
- Suite files left empty, and their entries in manifests, filters, and docs

Facts that looked worth a test and belong to another checker move there: agreement between repository files to a repository rule, a forbidden form to lint, a compile fact to the type it describes. Behavior own code builds on a package's fact is tested through own interface.

## [03]-[REPLACEMENT]

Replace starts with the old test closed, its source open, and partitions listed from that source, as an edited test keeps its author's case list and values. Rebuild keeps behavior and expected value and writes the faulty part again. Merge moves each partition to the test with the stronger oracle at the lower scope. Ask names the test a characterization until the user decides its behavior. Faulty parts take these forms:

| [INDEX] | [FOUND]                                           | [REBUILD]                                                                      |
| :-----: | :------------------------------------------------ | :----------------------------------------------------------------------------- |
|  [01]   | Expected value from a production helper           | Literal worked by hand, or a published value at its published precision        |
|  [02]   | Own encoder feeding own decoder                   | Bytes another program wrote, and own bytes read by another program             |
|  [03]   | Joined booleans, count, or `contains`             | Whole value or exact list compared once                                        |
|  [04]   | Greater-than where a law is claimed               | Input simple enough to solve by hand, its exact ratio or area asserted         |
|  [05]   | Bound on work a worse algorithm meets             | Input on which the ruled-out algorithm exceeds the bound                       |
|  [06]   | Difference asserted alone                         | 3 arms: input changed, unrelated input changed, input restored                 |
|  [07]   | Symmetric law as sole oracle of a published rule  | Reference pair from its publication beside the law                             |
|  [08]   | Refusals alone                                    | One real success per operation, then refusals each naming the field refused    |
|  [09]   | Guard tested by its refusal alone                 | Refused input run past the guard once, showing the harm it prevents            |
|  [10]   | Silence read at one instant                       | Event that must follow sent after it, and the first one received is that event |
|  [11]   | Casts through internal types to read one field    | Outcome a user meets (rendered pixel, spoken label, sent bytes)                |
|  [12]   | Generated program matched as text                 | Program run on an input for each branch, its outcome asserted                  |
|  [13]   | Epsilon raised by trial                           | Tolerance carried from input precision through the operation (area times step) |
|  [14]   | Tour of members, or faults set and undone in turn | One test per behavior over a fixture sharing its costly host                   |
|  [15]   | Table value picking action or assertion           | One table per action, each row stating its expected value                      |
|  [16]   | Race hoped for by repetition                      | Each side signals, then waits for the other, so one interleaving is left       |
|  [17]   | Whole command line pinned                         | Tool asked what its command resolves to, or the run's outcome asserted         |

Expected bytes stated by their sender decide what a round trip cannot:

```python
def test_reads_back_its_own_timestamp():
    assert decode(encode(Delivery(sent=SENT))).sent == SENT


def test_reads_sent_as_unix_seconds():
    assert decode(b'{"sent": 1700000000}').sent == datetime(2023, 11, 14, 22, 13, 20, tzinfo=UTC)
```

Fields read as milliseconds pass the first test and fail the second.

## [04]-[STAND_INS]

Hand-written stand-ins are claims about a real thing, and moving off one tests them:
1. Find: runner's own feature, then platform's, then a double its owner publishes, then a container, each read at its installed version
2. Run: cases written against the stand-in run on the real peer before any is edited, and each disagreement is a fault the stand-in hid
3. Move: one suite at a time, the stand-in keeping faults a real peer will not produce on demand and no success case
4. Remove: stand-in, its own tests, and its settings once its last reader moves

| [INDEX] | [FOUND]                                            | [REBUILD]                                                                        |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Port picked, released, then handed to a server     | Server binds port 0 and reports its address, which is its ready signal           |
|  [02]   | Teardown scanning the machine for processes        | Process group or container the fixture made, each survivor failing the test      |
|  [03]   | Control server passing a container between workers | Container's id and address handed over as data, each worker attaching            |
|  [04]   | Engine started per test                            | One engine per run, tests kept apart by namespace                                |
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
|  [15]   | Network left open                                  | Non-loopback refused for every test, one fixture opening it by name              |

## [05]-[SUPPORT]

Support is rebuilt from its readers, as edits to its own text keep the shape that failed:
1. Calls: write the call each reader wants, holding only values that decide its result
2. Functions: derive the fewest functions serving every call, each hiding a resource's start, its ready state, and its end
3. Variation: pass what differs between calls as a value (event, answer, input), so combinations nobody listed work as well
4. Types: shape parameters so an input the function cannot serve does not compile or parse
5. Readers: change every one in the same edit, and delete the old names with nothing forwarding to new ones

Code moved to another file, nested under a new name, or split keeps its faults, and counts as rebuilt once its calls changed:

| [INDEX] | [FOUND]                                 | [REBUILD]                                                                                      |
| :-----: | :-------------------------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | Type or interface that refuses nothing  | Deleted, readers taking production's type, or construction refusing what its name rules out    |
|  [02]   | Loose functions held in one object      | Each exported by name from its subject's module, those sharing a resource becoming one fixture |
|  [03]   | Overload, mode, or function per variant | One function taking as a value what its variants differ by                                     |
|  [04]   | Guard, clamp, or default on bad input   | Narrower parameter type, guard deleted, so a wrong caller fails at its own line                |
|  [05]   | Wrapper around a runner member          | Member called in the test, its options set once in the runner's configuration                  |
|  [06]   | Copies of one builder or fake           | One builder, each difference an input, a fault in one copy, or a separate fixture              |
|  [07]   | Expected value or threshold in a helper | Literal in the case asserting it                                                               |
|  [08]   | Assertion callers repeat                | Check inside the helper, as its default for every reader                                       |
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

Shared support has one owner, placed by who reads it:
- One suite -> inside that suite's file
- One folder -> file beside its suites, named for what it builds
- More than one folder -> nearest folder above every reader
- More than one project -> support package of that language with a manifest, its readers declaring it as a dependency

Fixtures keep one shape:
- Value returned is all a test reads, with cleanup registered as soon as its resource exists
- Cleanup runs newest first through every step, and reports each failure beside the test's own
- State is reached through calls production offers, as a field set by hand describes a state no user meets
- Folder, environment, and clock are passed to code under test, the process keeping its own
- One hook for every test names what each left behind (tasks, handles, child processes, unexpected error output) and fails it
- Data shared across languages is one file beside its producer, read by each side

Support that gives verdicts (case runner, leak check, matcher) keeps a test feeding it one deliberate fault per rule, as its failure would turn every reader green.

## [06]-[FORMS]

Remove repetition by raising the form of a test, in table order. A helper extracted from a test's body leaves its repetition in place and moves input or expected value out of sight:

| [INDEX] | [REPETITION]                  | [FORM]                                     | [CONDITION]                         |
| :-----: | :---------------------------- | :----------------------------------------- | :---------------------------------- |
|  [01]   | Tests alike except for data   | Table or parameterized test                | Rows share action and assertion     |
|  [02]   | Rows following a rule         | Property                                   | One sentence states its rule        |
|  [03]   | Construction of valid objects | Builder with defaults                      | No default decides an outcome       |
|  [04]   | Environment setup             | Runner's fixture, lifecycle, or fake clock | Fixture returns a value             |
|  [05]   | Assertions on one concept     | Domain assertion or matcher                | Message names concept or law broken |
|  [06]   | Same cases for each backend   | One case set taking its backend            | Backends promise the same contract  |

## [07]-[PLACES]

Suites move and split in a change holding no edit to a test body, which keeps history readable and any difference in results attributable to the move:
- Suites holding unrelated modules split by module, which shows each module's missing cases
- Regression cases join the suite of the behavior they guard, and the fault's condition becomes the case name
- Rule shared by a family of members is tested once at its owner, each member keeping a case through its own connection
- Logic needing no host moves to a portable suite, and the host's suite keeps what calls the host
- Snapshots, fixtures, include patterns, and pipeline filters move with their suite, as a pattern left behind drops it from every run
- Runner lists the same test names before and after the move, a missing name marking a suite no pattern finds

## [08]-[REFACTORING]

Each step changes either production code or tests, and the side left alone checks the side that changed:

| [INDEX] | [CHANGED]       | [FIXED]         | [PROOF]                                   |
| :-----: | :-------------- | :-------------- | :---------------------------------------- |
|  [01]   | Production code | Tests           | Covering tests green per step             |
|  [02]   | Tests           | Production code | Every break caught before is caught after |

- Before a first production edit, apply breaks to code about to change and add a test for each break nothing catches
- Tests red under a behavior-preserving change show changed behavior or coupling, rewrite a coupled test at an interface in its own step
- When an interface changes on purpose, rewrite its tests for the new shape in a separate step
- Comparison proves only the breaks that were tried, choose breaks at each limit and branch a test names
- Use `code:rebuild` for production rebuilds
