---
name: benchmark
description: "Use when writing, reviewing, or pruning a benchmark, or proving code got faster, slower, or heavier, in any language, covering workloads, oracles, noise, comparison, and baselines"
---

# [CODE_BENCHMARK]

Benchmarks are decisions prepared in advance: each names an edit that turns it red and what somebody does then. Runners print a number for any code handed to them, and a number no decision reads costs machine time, reader time, and trust in every other result. Work goes from a question to a metric, a workload with an independent answer, a measured region, a comparison sized before collection, and one verdict.

- Use `code:test` for tests, a bound on counted work included

[REFERENCES]:
- [01]-[RUNNERS](references/runners.md): Cases in a named runner (Vitest, Google Benchmark, criterion, BenchmarkDotNet, JMH, hyperfine)
- [02]-[STATISTICS](references/statistics.md): Intervals computed from rounds, spread too wide to decide, many cases judged at once, and tails
- [03]-[MEMORY](references/memory.md): Allocation, retention, and peak memory as the measured quantity
- [04]-[MACHINES](references/machines.md): Hosts prepared for timing, hardware counters, and results that move with no code change
- [05]-[EXTERNAL](references/external.md): Work outside the calling thread (GPU passes, commands, databases, servers under load)

## [01]-[QUESTION]

Answers to each step exist before any benchmark code, and a step with no answer ends the work there:
1. Event: name what waits on the code (a person after a keystroke, a build after an edit, a machine bill) and profile that event whole
2. Operation: take the owned operation holding most of that time, its share being `s`
3. Break: name one edit to owned code that turns the result red (an index dropped, a copy per row, a cache key widened)
4. Shift: divide the smallest event slowdown somebody acts on by `s`, giving `shift`, an operation slowdown each run must catch
5. Decision: write what follows from each verdict (revert, accept with a reason, pick a form, buy a machine)

Question decides the design:

| [INDEX] | [QUESTION]                                   | [DESIGN]                                                                  |
| :-----: | :------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | Did a change slow the operation              | Durable case, both builds in one session                                  |
|  [02]   | Which form serves this caller                | Both forms over caller's regimes once, loser and benchmark deleted        |
|  [03]   | Does cost grow as the algorithm states       | One case over sizes, judged against the stated order                      |
|  [04]   | Does the event meet its time budget          | Event end to end on the slowest supported machine, at its budget quantile |
|  [05]   | Does the operation allocate or retain memory | Memory case in its own process                                            |
|  [06]   | Where does the time go                       | Profiler, as a benchmark states how much and never where                  |

- Durable cases go to operations an event waits on and own code decides, areas somebody waits on with no case coming first
- Packages and engines earn a case through own configuration, query, or call pattern, as an edit there can turn it red
- Profiles and flame graphs explain a verdict, and samples taken under a profiler decide none

## [02]-[METRIC]

Metric class decides what a result compares with:

| [INDEX] | [CLASS]       | [MOVES_WITH]                          | [COMPARED_WITH]                              |
| :-----: | :------------ | :------------------------------------ | :------------------------------------------- |
|  [01]   | Exact count   | Code, input, toolchain                | Stored count, one observation each           |
|  [02]   | Sampled count | Scheduler, JIT, allocator, kernel     | Stored medians of fresh processes            |
|  [03]   | Time          | Clock, heat, caches, layout, neighbor | Other build in the same session, on one host |

- Counts are exact once fresh processes repeat them to the unit, and sampled otherwise, whatever their name promises
- Take the cheapest metric its break moves: an exact count sees a change in one run on any machine, and time needs a session of rounds
- Time alone sees cache misses, mispredicted branches, waiting, and parallelism, as equal instruction counts run at different speeds
- Parallel operations take wall time and CPU time, as one falls while the other rises
- One quantity per operation has one name and one unit, and a rate derived from it (operations per second) belongs to the report alone
- Tail quantile `p` answers for calls a person meets one by one, in rounds holding many times `1 / (1 - p)` separately timed calls
- Counter readings of zero, below zero, or absent mean an unavailable instrument, and fail the metric in place of entering a record

## [03]-[WORKLOAD]

Inputs take the shape an event hands its operation, as cost follows input more than code:
- Shape: size distribution, key skew, duplicates, and nesting come from production data, pinned by content or generated from a fixed seed
- Regimes: each input property that switches a code path is one case (hit and miss, sorted and shuffled, disjoint and overlapping)
- Sizes: a size axis spans smallest to largest production input by a constant factor, with one size past the last cache level
- Variety: a batch holds distinct inputs in an order the branch predictor cannot learn, as one literal key measures a predictor and a warm line
- Visibility: inputs reach the operation as run-time values, as a compiler evaluates constant input while building
- State: caches, connections, and compiled code stand as the event finds them, cold and warm being separate cases
- Identity: `<operation>/<regime>/<size>-<unit>` names a case, and a changed input takes a new name, as old results no longer compare

## [04]-[ORACLE]

Every case checks its operation's answer against a source outside the measured code, as skipped work is fastest of all:
- Sources: a closed formula over the generator's parameters, an inverse operation, another program, or a published vector
- Strength: an inverse accepts wasteful answers, and a property known from construction (a count, a length, a volume) closes that gap
- Timing: checks run outside the clock, on a first call and after its series, as state carried between calls can spoil any of them
- Coverage: a digest of every output in a batch catches a wrong answer anywhere, where a check of the last output sees one
- Path: a case proves it reached its regime (a miss missed, a cache key changed), as a hit reads as a fast miss

Line diff below pairs each regime with the count of removed lines its construction fixes, over a measured `diff`, its `patch`, and pinned text in `corpus`:

```python
GAP: Final = 50
REVISIONS: Final = frozendict(
    scattered=(lambda lines: tuple(f"~{line}" if at % GAP == 0 else line for at, line in enumerate(lines)), lambda size: math.ceil(size / GAP)),
    moved=(lambda lines: (*lines[len(lines) // 2 :], *lines[: len(lines) // 2]), lambda size: size // 2),
    rewritten=(lambda lines: tuple(f"~{line}" for line in lines), lambda size: size),
)


@pytest.mark.parametrize("size", [10**power for power in (2, 3, 4)], ids="{}-lines".format)
@pytest.mark.parametrize("regime", REVISIONS)
def test_line_diff(benchmark: BenchmarkFixture, regime: str, size: int) -> None:
    revise, removed = REVISIONS[regime]
    before = tuple(f"{at} {text}" for at, text in zip(range(size), cycle(corpus)))
    after = revise(before)
    edits = benchmark(diff, before, after)
    assert patch(before, edits) == after
    assert sum(len(edit.removed) for edit in edits) == removed(size)
```

## [05]-[GROWTH]

Growth shows an algorithm's order changing before any one size looks slow. Each size pair gives one step, the exponent by which cost departs from its stated order:

```python
def drift(costs: Mapping[int, float], order: Callable[[int], float], /) -> tuple[float, ...]:
    return tuple(
        math.log(high * order(small) / (low * order(large))) / math.log(large / small)
        for (small, low), (large, high) in pairwise(sorted(costs.items()))
    )
```

- `drift(costs, lambda size: size * math.log2(size))` reads near 0 at each step for a sort, near 1 once it turns quadratic, near -1 once it skips work
- Limits on both sides sit halfway to the neighboring order, `0.5` between powers one apart, as a lower limit alone passes every slower order
- Fixed cost flattens small sizes and a cache level bends time upward, and a count of work shows order through both
- Cases with no size axis hold no growth to judge, and their cost goes through comparison alone

## [06]-[REGION]

Clock brackets the operation alone, for long enough that reading it costs nothing that matters:
- Setup: building input, opening files, compiling, and checking answers run before or after the clock
- Batch: calls per sample reach `resolution / error` in duration, `error` being a small part of `shift`, and divide each sample
- Spread: samples of a batch hold its mean, so a batch of many calls hides the tail a single slow call makes
- Consumption: each result goes to the runner's sink, and a lazy result is drained as its caller drains it, else a compiler or iterator skips it
- Mutation: an operation consuming its input takes a fresh copy per call, made outside the clock and in batches that fit memory
- Waiting: an asynchronous case includes its scheduler turn, which an empty asynchronous case measures
- Warmup: samples count from where windows of the series agree, as compiled code can stabilize late, never, or at a slower speed
- Collection: garbage collections inside a series belong to the operation that allocated, over a heap collected before it starts
- Instruments: allocation counters, tracers, and profilers run in a process of their own, as each slows or reorders timed work

Insertion mutates its buffer below, so criterion refills a batch of copies outside the clock and drops them there:

```rust
fn insertion(bench: &mut Criterion, corpus: &Corpus) {
    let mut group = bench.benchmark_group("buffer/insert-middle");
    (4..=7).map(|power| 10_usize.pow(power)).for_each(|size| {
        let text = corpus.prefix(size);
        _ = group.bench_with_input(BenchmarkId::from_parameter(format_args!("{size}-bytes")), &text, |bencher, text| {
            bencher.iter_batched_ref(|| Buffer::from(text), |buffer| buffer.insert(size / 2, black_box("x")), BatchSize::LargeInput);
        });
    });
    group.finish();
}
```

## [07]-[HOST]

Samples agree closely on a machine that slows all of them alike, so spread never shows a bad host:
- Build: released optimization settings, with sanitizers, debuggers, validation layers, and coverage off
- Load: one benchmark process runs at a time with cores left idle, and other work (builds, indexing, sync) is over before it starts
- State: power source, heat, clock policy, and core type are read at start and end, and a session where one changed is invalid
- Layout: link order, environment size, and address randomization move time with no code change, each process being one draw of them
- Sharing: virtual machines with neighbors compare counts, as their time measures neighbors

## [08]-[COMPARISON]

Rounds carry the evidence: one round is a fresh process of each build, and its observation is median cost per operation. Extra iterations inside a process sharpen one draw of layout, seeds, and compiled code, and add no round.

1. Errors: choose `alpha`, chance that a run over unchanged code reports any change, and `beta`, chance that a real `shift` goes unreported
2. Tests: count `tests`, every case and metric the run judges
3. Spread: run one build against itself and take `spread`, standard deviation of per-round log ratios of its noisiest case
4. Size: compute rounds, then fix cases, rounds, and limits before collecting
5. Collect: alternate which build goes first, so drift over the session falls on both
6. Estimate: take log ratio `ln(head / base)` per round, its typical value, and an interval at level `1 - alpha / tests`
7. Judge: read the interval against tolerance, half of `shift` on a log scale

```python
def rounds(alpha: float, beta: float, tests: int, spread: float, shift: float, /) -> int:
    z = NormalDist().inv_cdf
    tolerance = math.log1p(shift) / 2
    detected = math.pi / 3 * ((z(1 - alpha / (2 * tests)) + z(1 - beta / 2)) * spread / tolerance) ** 2
    return max(math.floor(math.log2(2 * tests / alpha)) + 1, math.ceil(detected))
```

First term is the fewest rounds any rank test can reach `alpha / tests` with, since `n` signs give `2 / 2ⁿ` at best. Second term is what detecting `shift` takes, and it grows with the square of spread, so a quieter case saves more than a longer session.

```bash
declare -ar order=('base head' 'head base')
for round in $(seq 0 $((rounds - 1))); do
    for build in ${order[round % 2]}; do
        "${trees}/${build}/${bench}" --json "${out}/${round}-${build}.json"
    done
done
```

| [INDEX] | [INTERVAL]                                         | [VERDICT] | [ACTION]                                                       |
| :-----: | :------------------------------------------------- | :-------- | :------------------------------------------------------------- |
|  [01]   | Whole above tolerance                              | Regressed | Profile both builds, then the decision written for it          |
|  [02]   | Whole below negative tolerance                     | Improved  | Oracle and reached regime read first, then the gain is claimed |
|  [03]   | Whole inside tolerance                             | Unchanged | Change stands on its other merits                              |
|  [04]   | Crossing a limit                                   | Undecided | New session, rounds sized from this session's spread           |
|  [05]   | Case, reading, or round missing, or a check failed | Invalid   | Run fails, cause fixed, no verdict drawn from the remainder    |

- Sessions extended until they agree, and red runs repeated until green, report luck, as each extra look is another chance to be wrong
- Means hide one stalled sample in every result, and a pair of means with no spread holds no comparison
- Shifts smaller than one clock step divided by calls per sample stay undecided whatever their interval
- Sampled counts compare independent groups of `r` processes each, run against record, `r` the least for which `2 / C(2r, r)` is under `alpha / tests`
- Exact counts compare one value with one value, every difference being real and tolerance stating the least one somebody acts on

## [09]-[BASELINE]

Counts compare with a stored record, and time compares with the other build:
- Key: records hold machine class, toolchain, instruction set, input digest, and case list, and a run compares only where all match
- First: a case enters with its record in one change, and a run finding no record says so as its own result, apart from a regression
- Coverage: a recorded case absent from a run fails it, as a renamed or filtered case otherwise passes unseen
- Update: a record moves by explicit command, in one change with the edit that moved its cost and the reason
- Drift: values inside tolerance leave the old record standing, as re-recording each one lets small losses add up unseen
- Ownership: one tool stores records and holds thresholds, the runner's own baseline store and limits staying off

## [10]-[SUITES]

Suites follow operations, and a reader finds a case by what is measured:
- Files: one file per operation or tight family, named for it, holding its cases and checks
- Cases: one row holds id, input, operation, and check, and one harness per runner reads rows for every project
- Fixtures: inputs build on demand, so running one case by name builds that case alone
- Quick mode: each case runs once with every check, fast enough for the edit loop, and judges no time
- Failures: a wrong answer throws inside its case with case id, expected, and actual, and any failed or skipped case fails the run
- Output: raw observations in acquisition order are kept, as summaries cannot be judged again under another test
- Budget: cost is cases times rounds times duration, and a suite too slow to run loses cases nobody decides by before it loses rounds

## [11]-[REVIEW]

Existing suites are judged case by case, deciding what a case is for before how well it measures:
1. Waits: list events somebody waits on from entry points and profiles, before opening the suite
2. Match: set each case beside an event, its break, and its decision, deleting a case that lacks one
3. Answer: read where each expected value comes from, replacing one the measured code produced
4. Break: apply the named edit and read its result, a case that stays green being rebuilt or deleted
5. Method: rebuild workload, region, and comparison faults
6. Gaps: write cases for waited events left with none, longest wait first
7. Remains: delete helpers, records, and settings that removed cases alone read

| [INDEX] | [FOUND]                                                         | [REBUILD]                                                   |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | No edit to owned code turns it red                              | Deleted                                                     |
|  [02]   | Forms raced for sport (hash lookup against linear scan)         | Deleted, or one-time choice over caller's regimes           |
|  [03]   | Package or engine measured at its defaults                      | Own configuration or call pattern, else deleted             |
|  [04]   | One size or one literal key                                     | Regimes and sizes of production input                       |
|  [05]   | Expected value from measured code or from an earlier run        | Formula, inverse, other program, or published vector        |
|  [06]   | Check for non-empty, type, or file signature                    | Property only a right answer has                            |
|  [07]   | Check on last result alone                                      | First call checked, digest over the series                  |
|  [08]   | Growth held from below alone, or judged with no size axis       | Drift limited on both sides, or no growth check             |
|  [09]   | Pair of means compared, or a ratio asserted once                | Paired rounds and interval against tolerance                |
|  [10]   | Retention read from one sample                                  | Slope of live bytes over batch sizes                        |
|  [11]   | Time compared with a stored time                                | Both builds in one session                                  |
|  [12]   | Default run failing for want of a record                        | Record committed with the case                              |
|  [13]   | Threshold set in runner and again in the tool judging it        | One tool holding it                                         |
|  [14]   | Assertion raised in teardown, reported as an unknown error      | Check inside its case                                       |
|  [15]   | Comparison helper called with one case                          | Case alone, helper deleted once no call compares            |
|  [16]   | Case red now and then, retried or given a wider limit           | Uncontrolled input found, else rounds sized from its spread |
|  [17]   | Files grouped by runner or metric, case model copied per folder | Files per operation, one case model                         |
|  [18]   | Throughput beside the latency it inverts                        | One of them                                                 |
