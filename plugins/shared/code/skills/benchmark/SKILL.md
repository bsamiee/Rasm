---
name: benchmark
description: "Use when writing, reviewing, or rebuilding benchmarks or proving code faster, slower, or heavier in any language, covering workloads, checks, noise, comparison, and harnesses"
---

# [CODE_BENCHMARK]

Benchmarks are decisions prepared in advance: each names an edit that turns it red and what somebody does then. Runners print a number for any code handed to them, and a number no decision reads costs machine time, reader time, and trust in every other result.

- Use `code:test` for tests, a bound on counted work included

[REFERENCES]:
- [01]-[EVALUATION](references/evaluation.md): Existing cases, harness code, and reports judged, with nothing changed
- [02]-[REBUILDING](references/rebuilding.md): Verdicts applied to a suite, and measured code made faster or lighter
- [03]-[STATISTICS](references/statistics.md): Intervals from rounds, results moving with no code change, many cases judged at once, and tails
- [04]-[RUNNERS](references/runners.md): Cases in a named runner (Vitest, Google Benchmark, criterion, BenchmarkDotNet, JMH, hyperfine)
- [05]-[INSTRUMENTS](references/instruments.md): Cost outside one thread's time (memory, contention, commands, browsers, servers, databases, GPUs)

## [01]-[QUESTION]

Answers to each step exist before any benchmark code, and a step with no answer ends the work there:
1. Event: name what waits on the code (a person after a keystroke, a build after an edit, a machine bill), its largest real input, and its limit
2. Operation: profile that event whole and take the call into owned code that holds most of its time, named for its goal (`load-catalog`)
3. Share: replace that operation with its stored answer and time the event again, `share` being the part of event time saved
4. Break: name one edit to owned code that turns the result red (an index dropped, a copy per row, a cache key widened)
5. Shift: divide the smallest event slowdown somebody acts on by `share`, giving `shift`, an operation slowdown each run must catch
6. Decision: write what follows from each verdict (revert, accept with a reason, pick a form, buy a machine)

Question decides the design:

| [INDEX] | [QUESTION]                                  | [DESIGN]                                                                  |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------------ |
|  [01]   | Did a change slow the operation             | Durable case, both builds in one session                                  |
|  [02]   | Which form serves this caller               | Both forms over caller's regimes once, loser and benchmark deleted        |
|  [03]   | Where does a curve bend, or 2 forms cross   | One case over sizes, each step read against the stated order              |
|  [04]   | Does the event meet its time budget         | Event end to end on the slowest supported machine, at its budget quantile |
|  [05]   | What do requests wait once they queue       | Load sent at a fixed arrival rate                                         |
|  [06]   | Where does time go, or what does it await   | Profiler or trace, as a benchmark states how much and never where         |
|  [07]   | Is the amount of work, or its growth, right | Test counting work                                                        |

- Durable cases go to operations an event waits on and own code decides, the longest wait with no case coming first
- Whole requests show waste a case per function takes as given: a call repeated per row, a result nobody reads, a cache never hit
- Slow paths a user reported make the strongest cases, each kept at the smallest input showing it
- Packages and engines earn a case through own configuration, query, or call pattern, as an edit there can turn it red
- Forms race while their choice is open and each can serve this caller, as a race its complexity settles (index against scan) decides nothing
- Operations with a `shift` no affordable session resolves are covered by the request holding them
- Profiles with cost spread evenly name no operation, and design decides there: reads, trips, and passes per request, estimated before building
- Profiles explain a verdict, and samples taken under a profiler decide none

## [02]-[METRIC]

Costs with a right answer known before any run are tests. Costs a compiler, allocator, runtime, or processor decides are benchmarks:

| [INDEX] | [COST]                                  | [TEST]                          | [BENCHMARK]                                  |
| :-----: | :-------------------------------------- | :------------------------------ | :------------------------------------------- |
|  [01]   | Work (calls, queries, copies, commands) | Bound its algorithm gives       | None                                         |
|  [02]   | Growth                                  | Counted work over sizes         | Time over sizes, where layout decides        |
|  [03]   | Allocations                             | Zero, or a promised number      | Number no contract states, between builds    |
|  [04]   | Retained memory                         | No growth over repeated cycles  | Live bytes per loaded item                   |
|  [05]   | Peak memory                             | Stated ceiling at largest input | Change with no ceiling stated                |
|  [06]   | Artifact size                           | Budget over the build's output  | None                                         |
|  [07]   | Instructions                            | None                            | Change too small for a clock, between builds |
|  [08]   | Time, tails, contention, startup        | None                            | Change between builds                        |

Metric class decides what a result compares with:

| [INDEX] | [CLASS]       | [MOVES_WITH]                          | [COMPARED_WITH]                              |
| :-----: | :------------ | :------------------------------------ | :------------------------------------------- |
|  [01]   | Exact count   | Code, input, toolchain                | Base build's count, one observation each     |
|  [02]   | Sampled count | Scheduler, JIT, allocator, kernel     | Base build's medians of fresh processes      |
|  [03]   | Time          | Clock, heat, caches, layout, neighbor | Other build in the same session, on one host |

- Counts are exact once fresh processes repeat them to the unit, and sampled otherwise, whatever their name promises
- Take the cheapest metric its break moves: an exact count sees a change in one run on any machine, and time needs a session of rounds
- Counts catch lost work and broken growth, and speed is claimed from time alone, as equal instruction counts run at different speeds
- Costs divide by what a caller asked for (request, document, frame), as a unit the change can shrink (bytes read, calls made) reverses a verdict
- Metrics a change improves are read beside the one it can spend: time with peak memory, throughput with tail, own speed with a neighbor's wait
- Parallel operations take wall time and CPU time, as one falls while the other rises
- One quantity per operation has one name and one unit, and a rate derived from it (operations per second) belongs to the report alone
- Tail quantile `p` answers for calls a person meets one by one, in rounds holding many times `1 / (1 - p)` separately timed calls
- Readings of zero, below zero, or absent mean not measured until a control of known cost reads right, and fail the metric

## [03]-[WORKLOAD]

Inputs take the shape an event hands its operation, as cost follows input more than code:
- Shape: size distribution, key skew, duplicates, and nesting come from production data, frozen with its origin or generated from a fixed seed
- Regimes: each input property that switches a code path is one case (hit and miss, sorted and shuffled, disjoint and overlapping)
- Quantities: each quantity code loops over (items, item length, matches, depth, distinct keys) grows alone, as growth in one hides behind another
- Products: an operation over a pair of inputs runs small with large both ways, and large with large
- Sizes: at least 4 sizes a constant factor apart span smallest to largest production input, from one generator with one changing number
- Steps: a size sits on each side of every threshold in the code (buffer, growth step, parallel cutoff, clamp), and one past the last cache level
- Order: keys come in orders callers produce (sorted, reversed, shuffled, read from a like structure), as construction order favors prefetching
- Variety: a batch holds distinct inputs past what a branch predictor learns, as one literal key or one repeated random array is a predicted input
- Types: code specialized at run time gets a case over the mix of types its program sends, beside one type alone
- Dependence: a step choosing its input from the last result measures latency, independent steps measure throughput, and a case's name says which
- Visibility: inputs reach the operation as run-time values, as a compiler evaluates constant input while building
- State: caches, connections, spare capacity, and compiled code stand as the event finds them, cold and warm being separate cases
- Identity: `<operation>/<regime>/<size>-<unit>` names a case, and a changed input takes a new name, as old results no longer compare

## [04]-[CHECK]

Every case checks its operation's answer against a source outside the measured code, as skipped work is fastest of all:
- Sources: a closed formula over the generator's parameters, an inverse operation, another program, or a published vector
- Strength: the fastest wrong versions (empty, input returned, last answer returned, half the items) each fail, an inverse alone accepting waste
- Retained answers: a batch alternates inputs with different answers, as an operation returning its previous result passes on one input
- Evolving state: a simulation's output differs from every earlier step, as a step returning its input passes a check for finite values
- Timing: checks run outside the clock on a call after the series, as state kept between calls spoils late ones, or on any call given fresh state
- Coverage: a digest of every output in a batch catches a wrong answer anywhere, where a check of the last output sees one
- Path: a case proves it reached its regime (a miss missed, a cache key changed, a request ran unqueued), as a hit reads as a fast miss

Line diff below pairs each regime with the count of removed lines its construction fixes, over a measured `diff`, its `patch`, and pinned text in `corpus`:

```python
GAP: Final = 50
REVISIONS: Final = frozendict(
    scattered=(lambda lines: tuple(f"~{line}" if at % GAP == 0 else line for at, line in enumerate(lines)), lambda size: math.ceil(size / GAP)),
    moved=(lambda lines: (*lines[len(lines) // 2 :], *lines[: len(lines) // 2]), lambda size: size // 2),
    rewritten=(lambda lines: tuple(f"~{line}" for line in lines), lambda size: size),
)


@pytest.mark.parametrize("size", [100 * 4**power for power in range(4)], ids="{}-lines".format)
@pytest.mark.parametrize("regime", REVISIONS)
def test_line_diff(benchmark: BenchmarkFixture, regime: str, size: int) -> None:
    revise, removed = REVISIONS[regime]
    before = tuple(tuple(f"{at} {text}" for at, text in enumerate(islice(cycle(corpus), start, start + size))) for start in range(len(corpus)))
    after = tuple(map(revise, before))
    edits = benchmark(lambda: tuple(map(diff, before, after)))
    assert tuple(map(patch, before, edits)) == after
    assert {sum(len(edit.removed) for edit in found) for found in edits} == {removed(size)}
```

Each line of `corpus` opens one document, a round's time divides by their count, and `edits` comes from a call after the series.

## [05]-[REGION]

Clock brackets the operation alone, over enough calls to make reading it negligible:
- Setup: building input, opening files, compiling, and checking answers run before or after the clock
- Batch: calls per sample reach `resolution / error` in duration, `error` being a small part of `shift`, and both builds take one batch size
- Length: samples stay well under a scheduler's time slice, as longer ones hold other processes
- Overhead: an empty case states clock and harness cost, and a longer batch shrinks it, as subtracting it adds its noise and clamps at zero
- Spread: samples of a batch hold its mean, so a batch of many calls hides the tail a single slow call makes
- Consumption: each result reaches a sink or check, lazy ones drained, as a compiler deletes unread work and hoists a call repeated on one input
- Mutation: an operation consuming its input takes a fresh copy per call, made outside the clock and in batches that fit memory
- Constancy: each call ends in the state it began, an insert paired with its removal, as growing state lets iteration count decide the result
- Release: freeing a result counts where its caller frees it, as results held past the clock keep an allocator from reusing memory
- Waiting: an asynchronous case includes its scheduler turn, which an empty asynchronous case measures
- Warmup: samples count from where windows of the series agree, as compiled code can stabilize late, never, or at a slower speed
- Collection: garbage collections inside a series belong to the operation that allocated, over a heap collected before it starts
- Instruments: allocation counters, tracers, and profilers run in a process of their own, as each slows or reorders timed work

Insertion mutates its buffer below, so criterion refills a batch of copies outside the clock, and a lazy cell builds and checks one size once its case starts:

```rust
fn insertion(bench: &mut Criterion, corpus: &Corpus) {
    let mut group = bench.benchmark_group("buffer/insert-middle");
    (0..4).map(|power| 4_096 << (3 * power)).for_each(|size| {
        let insert = |buffer: &mut Buffer| buffer.insert(size / 2, black_box("x"));
        let text = LazyCell::new(|| {
            let text = corpus.prefix(size);
            let (head, tail) = text.split_at(size / 2);
            let mut buffer = Buffer::open(text);
            insert(&mut buffer);
            assert_eq!(buffer.to_string(), [head, "x", tail].concat());
            text
        });
        _ = group.bench_function(BenchmarkId::from_parameter(format_args!("{size}-bytes")), |bencher| {
            bencher.iter_batched_ref(|| Buffer::open(&text), insert, BatchSize::LargeInput);
        });
    });
    group.finish();
}
```

`Buffer::open` leaves the spare room an open document has, as a plain clone holds none and its first insertion reallocates.

## [06]-[GROWTH]

Time over sizes shows what counted work cannot: fixed cost, a cache edge, a switch of algorithm. Each size pair gives one step, the exponent by which cost departs from its stated order:

```python
def drift(costs: Mapping[int, float], order: Callable[[int], float], /) -> tuple[float, ...]:
    return tuple(
        math.log(high * order(small) / (low * order(large))) / math.log(large / small)
        for (small, low), (large, high) in pairwise(sorted(costs.items()))
    )
```

- `drift(costs, lambda size: size * math.log2(size))` reads near 0 for a sort, climbs toward 1 once quadratic, and falls below -1 for skipped work
- Sizes start above any size where the stated order is zero (`log2` of 1), as a step from zero has no exponent
- Limits on both sides sit halfway to the neighboring order, `0.5` between powers one apart, as a lower limit alone passes every slower order
- Steps rising with size show a higher order taking over while each one is inside its limit, and a pair of sizes fits any order
- Fixed cost flattens small sizes, so sizes start where an empty input's cost is a small part of the total
- Time steps above 0 beside level steps of counted work point at data layout, and steps above 0 in both point at logic

## [07]-[CONTROLS]

Benchmarks are tested before they are trusted, as nothing in a green run shows a case could have failed:

| [INDEX] | [PLANTED]                                    | [EXPECTED]        | [MISS_REVEALS]                                     |
| :-----: | :------------------------------------------- | :---------------- | :------------------------------------------------- |
|  [01]   | Operation's body emptied                     | Check fails       | Check a lazy answer passes                         |
|  [02]   | Empty case through the same harness          | Cost near nothing | Harness cost inside the region                     |
|  [03]   | Operation called twice                       | Cost doubles      | Deleted work, a cached answer, or a clock's step   |
|  [04]   | Break named for the case                     | Red               | Wrong workload, region, or bound                   |
|  [05]   | One build against itself, built twice        | Unchanged         | Order bias, dependent samples, too narrow interval |
|  [06]   | Slowdown of `shift`                          | Regressed         | Too few rounds, or work outside the clock          |
|  [07]   | Known number of allocations, one on a worker | That number       | Instrument missing a path or a thread              |
|  [08]   | One object kept per call                     | Live bytes rise   | Median or peak standing in for retention           |
|  [09]   | Case that throws                             | Run fails         | Absent cases pass unseen                           |

- Rows 01 to 04 run once per case before it joins a suite, the planted edit then removed
- Rows 05 to 09 run per harness, on each change to harness, runner, toolchain, or machine, as one harness fault biases every suite alike
- Cases failing row 04 are rebuilt or deleted, and a harness failing row 05 gets its cause fixed under an unchanged tolerance
- Cases no edit of a change reaches stay in its run, as their movement is noise no claimed gain can sit under
- Readings under a physical bound (a pass over bytes faster than copying them) mean the work left the region, however steady they are

## [08]-[HOST]

For heavy portable probes, run both variants in one sandbox from the checkout. Use `navgan run --scratch <dir> <command>` for temporary inputs or `navgan run --commit HEAD <command>` for committed inputs. Measure inside the command to exclude transfer and preparation.

Conditions are set by how a session runs. Samples agree closely on a machine slowing all of them alike, so spread never shows a bad host:
- Build: released artifact at product settings and public entry point, with sanitizers, debuggers, validation layers, and coverage off
- Load: one benchmark process runs at a time with cores left idle, after other work (builds, indexing, sync) is over
- Fixed: thread count, priority class, heap limit, power source, and environment variables are set by the run, alike for both builds
- Drifting: heat, clock speed, and background work reach both builds through alternation, with no reading of them deciding a result
- Layout: link order, environment size, and address randomization move time with no code change, each process being one draw of them
- Sharing: virtual machines with neighbors compare counts, and time there compares builds inside one job

## [09]-[COMPARISON]

Rounds carry the evidence: one round is a fresh process of each build, and each process gives one observation. Extra iterations inside a process sharpen one draw of layout, seeds, and compiled code, and add no round.

1. Claim: choose each process's observation, median for a typical wait, mean for a bill or throughput, quantile for a tail
2. Errors: choose `alpha`, chance of reporting a change in unchanged code, and `beta`, chance of leaving `shift` or no change undecided
3. Tests: count `tests`, every case and metric the run judges
4. Spread: run one build against itself for `rounds` at zero spread, and take `spread`, deviation of per-round log ratios of its noisiest case
5. Size: compute rounds, then fix cases, rounds, and limits before collecting
6. Collect: alternate which build goes first, so drift over the session falls on both
7. Estimate: run `shifted` over each case's observations at `alpha / tests`, giving lower limit, typical shift, and upper limit of `ln(head / base)`
8. Judge: read the interval against tolerance, half of `shift` on a log scale, which leaves a real `shift` and no change equal room to be told apart

```python
def rounds(alpha: float, beta: float, tests: int, spread: float, shift: float, /) -> int:
    z = NormalDist().inv_cdf
    limit = z(1 - alpha / (2 * tests))
    tolerance = math.log1p(shift) / 2
    detected = math.pi / 3 * ((limit + z(1 - beta / 2)) * spread / tolerance) ** 2 + limit**2 / 2
    return max(math.floor(math.log2(2 * tests / alpha)) + 1, math.ceil(detected))
```

First term is the fewest rounds any rank test can reach `alpha / tests` with, since `n` signs give `2 / 2ⁿ` at best. Second term sizes an interval narrow enough to sit on one side of a limit: `1 - beta / 2` covers both limits around no change, `π / 3` is what ranks cost over means on normal data, and `limit² / 2` pays for a spread known from few rounds. It grows with the square of spread, so a quieter case saves more than a longer session.

Every other pair below runs in reverse, as `draw / 2` is its round:

```bash
builds=(base head)
for ((draw = 0; draw < 2 * rounds; draw++)); do
    build=${builds[(draw + draw / 2) % 2]}
    "${trees}/${build}/${bench}" --json "${out}/$((draw / 2))-${build}.json"
done
```

Pairs give one log ratio each. Typical shift is the median of their pairwise means, which one stalled round barely moves, and limits cut those sorted means where an exact signed-rank distribution leaves `alpha / 2` on each side:

```python
def shifted(base: NDArray[np.float64], head: NDArray[np.float64], alpha: float, /) -> tuple[float, float, float] | None:
    ratios = np.log(head / base)
    means = np.sort(np.add.outer(ratios, ratios)[np.triu_indices(len(ratios))] / 2)
    sums = reduce(np.convolve, (np.array([1.0, *[0.0] * (rank - 1), 1.0]) for rank in range(1, len(ratios) + 1)))
    cut = int(np.searchsorted(np.cumsum(sums) / sums.sum(), alpha / 2, side="right"))
    return (float(means[cut - 1]), float(np.median(means)), float(means[-cut])) if cut else None
```

- `sums` counts sign assignments giving each rank sum, so limits are exact at any round count
- `None` means too few rounds for `alpha`, as no arrangement of signs is rare enough to exclude anything
- Limits are judged against log tolerance, and `math.expm1` turns them into relative change for a report

Limits read against tolerance give one verdict:

| [INDEX] | [INTERVAL]                                         | [VERDICT] | [ACTION]                                                    |
| :-----: | :------------------------------------------------- | :-------- | :---------------------------------------------------------- |
|  [01]   | Whole above tolerance                              | Regressed | Profile both builds, then the decision written for it       |
|  [02]   | Whole below negative tolerance                     | Improved  | Check and reached regime read, then gain shown in its event |
|  [03]   | Whole inside tolerance                             | Unchanged | Change stands on its other merits                           |
|  [04]   | Crossing a limit                                   | Undecided | New session, rounds sized from this session's spread        |
|  [05]   | Case, reading, or round missing, or a check failed | Invalid   | Run fails, cause fixed, no verdict drawn from the remainder |

- Sessions extended until they agree, and red runs repeated until green, report luck, as each extra look is another chance to be wrong
- Slow samples stay in the report, as collections, resizes, and lock waits are cost the code causes
- Shifts smaller than one clock step divided by calls per sample stay undecided whatever their interval
- Time moving with level instruction counts is code placement until builds linked in another order agree on it
- Sampled counts compare independent groups of `r` processes per build, `r` the least for which `2 / C(2r, r)` is under `alpha / tests`
- Exact counts compare one value with one value, every difference being real and tolerance stating the least one somebody acts on

## [10]-[BASE_BUILD]

Every metric, count and time alike, compares the working tree with the merge base of `HEAD` and the main branch, both run in one session on one host:
- Base: one merge-base checkout builds from the build graph's cache and serves every round, as a rebuild per round measures the build
- Records: no count, time, or result is stored for a later run, as a stored value judges a later toolchain, host, or input beside the code
- Toolchain counts: instructions, cycles, sampled bytes, and binary sizes compare between builds, as both share the toolchain and host that move them
- Coverage: a case the base measures and the head lacks fails the run, as a renamed or filtered case otherwise passes unseen
- Additions: a case the head adds is reported and judged from the next change on, as its base never ran it
- Report: one current report per target replaces the last, holding both builds and every comparison, with round outputs gone once decoded
- Breaks: each case names the change turning it red and the metric that change moves, and a case naming none goes with its inputs
- Ownership: one tool pairs builds and holds thresholds, the runner's own stored baselines, comparisons, and limits staying off

## [11]-[SUITE]

Suites follow operations, and a reader finds a case by what is measured:
- Files: cases of one subject share a file named for it, inputs and checks beside them, and unrelated subjects part
- Cases: one row holds id, input, operation, and check, with clocks, batches, processes, and statistics belonging to runner and harness
- Fixtures: inputs build on demand, so running one case by name builds that case alone
- Quick mode: each case runs once with every check, fast enough for the edit loop, and judges no time
- Failures: a wrong answer throws inside its case with case id, expected, and actual, and any failed or skipped case fails the run
- Regressions: a red case comes with its place, read from a profile or a count per call site taken in a separate run
- Output: raw observations in acquisition order are kept, as drift disappears once they are sorted or summarized
- Budget: cost is cases times rounds times duration, and a session past its time drops cases no decision reads, every other case keeping its rounds
