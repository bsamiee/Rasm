# [REBUILDING]

Rebuilding acts on a verdict already given, one kind of change per step, and leaves a suite catching every break it caught before that stood for a decision.

## [01]-[ORDER]

Steps run from what costs no detection to what adds some, each building on files the last one left:
1. Record: breaks the suite catches and its run time, as a list every later step is held to
2. Delete: tests that decide nothing, before anyone spends work on their form
3. Infrastructure: hand-written stand-ins replaced, as replacements written on a stand-in inherit its faults
4. Support: one owner per shared resource, answers returned to their cases
5. Place: suites split and moved with no edit to a test body
6. Apply: write replacements and merged rows, see each red on its break, then delete the old test
7. Form: raise repetition left once duplicates are gone
8. Fill: write tests for partitions left with none, by worth

Verdicts name what happens to a test, its support, or its place:
- Replace -> test deleted, its partition tested anew from its source, as an edited test keeps its author's case list and values
- Rebuild -> behavior and expected value kept where their source holds them, the faulty part written again
- Merge -> case joins the test with the stronger oracle at the lower scope, every partition the merged tests held kept
- Delete -> test goes with no successor, a behavior own code builds on that fact being tested through own interface
- Label -> characterization stated in the test's name until the user decides its behavior
- Keep -> test stays as written, as restyling a sound test risks its detection for no gain
- Inline -> value or helper written into the case or suite reading it
- Move -> file goes to its subject or its readers, content unchanged
- Split -> one file or fixture per subject
- Substitute -> owner's version takes every reader, and the hand-written one is deleted

Suites end catching every earlier break that stood for a decision, at the same or lower run time. Breaks caught before and missed after name partitions the rebuild dropped, which return from their source before the old test goes.

## [02]-[DELETION]

Deleting a test leaves behind what it alone kept alive, removed in the same change:
- Fixtures, snapshots, doubles, helpers, runner settings, and packages a deleted test alone read
- Production members, exports, and visibility opened for a test, with the parameter or flag that fed it
- Container images, services, and secrets declared for it in workspace and pipeline files
- Suite files left empty, and their entries in manifests, filters, and docs

Facts that looked worth a test and belong to another checker move there: agreement between repository files to a repository rule, a forbidden form to lint, a compile fact to the type it describes.

## [03]-[REPLACEMENT]

Replacement starts with the old test closed, its source open, and partitions listed from that source. Faulty parts take these forms:

| [INDEX] | [FOUND]                                          | [REBUILD]                                                                      |
| :-----: | :----------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Expected value from a production helper          | Literal worked by hand, or a published value at its published precision        |
|  [02]   | Own encoder feeding own decoder                  | Bytes another program wrote, and own bytes read by another program             |
|  [03]   | Joined booleans, count, or `contains`            | Whole value or exact list compared once                                        |
|  [04]   | Greater-than where a law is claimed              | Input small enough to count or solve, its exact ratio or area asserted         |
|  [05]   | Symmetric law as sole oracle of a published rule | Reference pair from its publication beside the law                             |
|  [06]   | Refusals alone                                   | One real success per operation, then refusals each naming the field refused    |
|  [07]   | Casts through internal types to read one field   | Outcome a user meets (rendered pixel, spoken label, sent bytes)                |
|  [08]   | Epsilon raised by trial                          | Tolerance carried from input precision through the operation (area times step) |
|  [09]   | Tour of members                                  | One test per behavior over a fixture sharing its costly host                   |
|  [10]   | Race hoped for by repetition                     | Interleaving forced by a gate, or an assertion true under each one             |
|  [11]   | Whole command line pinned                        | Tool asked what its command resolves to, or the run's outcome asserted         |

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

| [INDEX] | [FOUND]                                            | [REBUILD]                                                                       |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Port picked, released, then handed to a server     | Server binds port 0 and reports its address, which is its ready signal          |
|  [02]   | Teardown scanning the machine for processes        | Process group or container the fixture created, ended whole                     |
|  [03]   | Control server passing a container between workers | Container's id and address handed over as data, each worker attaching           |
|  [04]   | Engine started per test                            | One engine per run, tests kept apart by namespace                               |
|  [05]   | Deadline typed in each suite                       | Event awaited, runner's limit standing behind it alone                          |
|  [06]   | Sleep past a timeout                               | Fake clock: nothing one unit before the deadline, outcome at it                 |
|  [07]   | Stub executable accepting any argument             | Wrapper that records its call and runs the real tool                            |
|  [08]   | Report format typed from memory                    | File the real tool wrote, kept with the command that wrote it                   |
|  [09]   | Inherited environment minus a list                 | Empty environment with named variables added, home and temporary folder its own |
|  [10]   | Expected value chosen by platform                  | Platform passed in as a value, one row per side, every host running each        |
|  [11]   | Missing tool skipped in a test body                | Host requirement declared to the runner, absence failing or reported as a skip  |
|  [12]   | Machine's font, layout, or inventory               | Bundled file, or an item the test registers and removes                         |
|  [13]   | Network left open                                  | Non-loopback refused for every test, one fixture opening it by name             |

## [05]-[SUPPORT]

Shared support has one owner, placed by who reads it:
- One suite -> inside that suite's file
- One folder -> file beside its suites, named for what it builds
- More than one folder -> nearest folder above every reader
- More than one project -> support package of that language with a manifest, its readers declaring it as a dependency

Copies merge by what differs between them, each difference being an input, a fault in one copy, or a separate fixture:
1. List: readers, and what each reads from its copy
2. Return: expected values, thresholds, and verdicts to the cases that assert them
3. Split: each flag or mode into a fixture of its own, and each subject into its own file
4. Tighten: strictest behavior any caller added becomes the default, and callers drop their extra assertion
5. Replace: every reader in the same change, copies deleted

Fixtures keep one shape:
- Value returned is all a test reads, with cleanup registered as soon as its resource exists
- State is reached through calls production offers, as a field set by hand describes a state no user meets
- Folder, environment, and clock are passed to code under test, the process keeping its own
- One hook for every test names what each left behind (tasks, handles, child processes, unexpected error output) and fails it
- Data shared across languages is one file beside its producer, read by each side

Support simple enough to read needs no suite. Support that gives verdicts (case runner, leak check, matcher) keeps one test feeding it a deliberate fault it must report, as its failure would turn every reader green.

## [06]-[FORMS]

Remove repetition by raising the form of a test, in table order. A helper extracted to shorten a test leaves its repetition in place and moves input or expected value out of sight:

| [INDEX] | [REPETITION]                   | [FORM]                                     | [CONDITION]                         |
| :-----: | :----------------------------- | :----------------------------------------- | :---------------------------------- |
|  [01]   | Tests alike except for data    | Table or parameterized test                | Rows share action and assertion     |
|  [02]   | Rows following a rule          | Property                                   | One sentence states its rule        |
|  [03]   | Construction of valid objects  | Builder with defaults                      | No default decides an outcome       |
|  [04]   | Environment setup              | Runner's fixture, lifecycle, or fake clock | Fixture returns a value             |
|  [05]   | Assertion lines on one concept | Domain assertion or matcher                | Message names concept or law broken |
|  [06]   | Same cases for each backend    | One case set taking its backend            | Backends promise the same contract  |

## [07]-[PLACES]

Suites move and split in a change holding no edit to a test body, which keeps history readable and any difference in results attributable to the move:
- Suites bundling modules under a joined name split by module, which shows each module's missing cases
- Suites outgrowing one read split by concepts their module exposes, independent subjects (rules, commands) taking a case file each
- Regression cases join the suite of the behavior they guard, and the fault's condition becomes the case name
- Rule shared by many members is tested once at its owner, each member keeping one case through its own connection
- Logic needing no host moves to a portable suite, and the host's suite keeps what calls the host
- Snapshots, fixtures, include patterns, and pipeline filters move with their suite, as a pattern left behind drops it from every run
- Runner's test count matches before and after the move, a lower count naming a suite no pattern finds

## [08]-[REFACTORING]

Each step changes either production code or tests, and the side left alone checks the side that changed:

| [INDEX] | [CHANGED]       | [FIXED]         | [PROOF]                                   |
| :-----: | :-------------- | :-------------- | :---------------------------------------- |
|  [01]   | Production code | Tests           | Covering tests green per step             |
|  [02]   | Tests           | Production code | Every break caught before is caught after |

- Before a first production edit, apply breaks to code about to change and add a test for each break nothing catches
- Tests red under a behavior-preserving change show changed behavior or coupling, rewrite a coupled test at an interface in its own step
- When an interface changes on purpose, rewrite its tests for the new shape in a separate step
- Tests rewritten under fixed code keep every partition and independent expected value they held
- Comparison proves only the breaks that were tried, choose breaks at each limit and branch a test names
- Use `code:rebuild` for production rebuilds
