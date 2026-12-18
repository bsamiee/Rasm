# [STATISTICS]

Rounds are few, skewed, and cheap to misread, so judgment rests on ranks, exact distributions, and limits fixed before collection.

## [01]-[RANKS]

Signed ranks hold at few rounds where other methods fail, under conditions a series can break:
- Rounds with equal medians hold a ratio of zero and stay in the means, and a rank test drops them from its ranks, losing their evidence
- Many equal medians point at a clock step, and longer batches separate them
- Ranks of pairs assume ratios spread alike above and below their middle, which alternating build order gives and a fixed order breaks
- Normal approximations misstate small probabilities at few rounds, and serve past the point where exact counting costs anything
- Bootstraps over few rounds cover less than their stated level, as resamples hold no value more extreme than the rounds drawn

## [02]-[SPREAD]

Cost varies between calls, between processes, and between builds of one source, and only repetition at a level averages that level out. With `p` processes of `i` iterations, variance of the mean is:

```text
between² / p + within² / (p · i)
```

- Iterations shrink the second term alone, and process count sets a limit more iterations never pass
- Best iteration count per process is `√(start / iteration · within² / between²)`, `start` being time a process spends before its first sample
- Builds that vary through link order or code placement need rounds over rebuilt binaries, as every process of one binary shares its placement
- Serial dependence inside a process (clock drift, heap growth) makes iterations agree more than independent ones, so their own interval is too narrow

Wide spread takes its cause before more rounds, read from raw values in acquisition order:

| [INDEX] | [SIGN]                              | [CAUSE]                                   | [CHANGE]                                           |
| :-----: | :---------------------------------- | :---------------------------------------- | :------------------------------------------------- |
|  [01]   | Falling, then level                 | Warmup inside the series                  | Start moved to the level part                      |
|  [02]   | Fast first seconds, then level      | Boost clock                               | Fixed clock, or warmup until level                 |
|  [03]   | Rising inside one case              | Growing heap, or state kept between calls | State rebuilt per batch                            |
|  [04]   | Rising across cases over minutes    | Heat or power limit                       | Builds alternated, shorter session                 |
|  [05]   | All cases slower alike              | Background work, battery, or power mode   | Work ended, then a new session                     |
|  [06]   | Levels apart by core speed ratio    | Efficiency cores                          | Priority class set on the working thread           |
|  [07]   | Levels switching inside a process   | Code compiled again                       | Longer warmup, checked in a compilation log        |
|  [08]   | Levels held for a whole process     | Address, link, environment, or hash seed  | Rounds over processes and rebuilt binaries         |
|  [09]   | One case moved by edits elsewhere   | Code or loop alignment                    | Alignment fixed by compiler option in both builds  |
|  [10]   | Slower once another case runs first | Heap, predictor, or type profile          | Process per case                                   |
|  [11]   | Regular spikes                      | Collector or timer                        | Kept when own allocation causes it, longer samples |
|  [12]   | Long pauses in few samples          | Interrupts, page faults, or paging        | Idle core, memory touched in setup                 |
|  [13]   | Few distinct values                 | Clock step                                | Larger batch                                       |
|  [14]   | Verdict changing with each rebuild  | Operation sensitive to placement          | Counts judged, or the operation itself made steady |

- Pinning a process to a core removes migration where a system offers it, and systems without it choose a core by thread priority class
- Thread class is set on the thread doing work, as pools and dispatch queues assign their own
- Sibling hardware threads share caches and execution units, so a sibling left busy halves a core in part
- Timers advance in steps from under one to tens of nanoseconds by platform, whatever unit they print
- Clock policy that scales with load charges short samples for ramp-up, so a fixed frequency or continuous load precedes the series
- Vector width and parallel width lower the clock for neighbors and for code that follows
- Machines index, scan, and sync for a while after a start or update, and a session waits until that work ends
- Page cache state is part of a case: warmed by reading inputs, or cold through dropped caches or fresh files

## [03]-[COUNTS]

Sampled counts compare 2 independent groups of fresh processes, one per build, as their noise is each process's own draw and holds no drift a pair cancels:
- Rank sum test counts (base, head) pairs with a higher head value, a tie counting half
- Typical shift is the median of all differences between a head value and a base value, with limits cut from them once sorted
- Groups of equal size separate best, and `C(2r, r)` arrangements of labels bound the smallest probability they reach
- Counts taking few distinct values tie often, and permuting labels over average ranks keeps probability exact where a table assumes none tie
- Counts that jump between fixed levels (an allocator growing, a tier compiled) compare as shares of processes at each level

## [04]-[FAMILIES]

Every case and metric judged is one more chance of a false report, and `tests` unchanged cases at level `alpha` give `1 - (1 - alpha)^tests`:
- Dividing `alpha` by `tests` bounds chance of any false report, and fits suites where each report stops work
- Ranking probabilities and reporting each up to largest `k` with `p(k) ≤ k · alpha / tests` bounds the share of false reports, and finds more
- Probabilities ranked that way test shift past tolerance, so each ratio loses log tolerance toward zero before its rank
- Intervals shown for `k` reported cases widen to level `1 - k · alpha / tests`, as cases picked for their size look larger than they are
- Family is every case and metric collected, as choosing it after a look drops the chances already taken
- Suite totals hide a loss in one case behind gains in others, so each case is judged before any total is read
- Total over a suite is a geometric mean of ratios, and an arithmetic mean of ratios changes its winner with the choice of base

## [05]-[TAILS]

- Quantiles take one estimate per round, and rounds pair them as they pair medians
- Share of calls past a quantile moves in steps of one call, so a round of `n` calls places `p` with error near `√(p(1 - p) / n)` of rank
- Quantiles of batches, windows, or hosts have no meaningful average, and merged raw values or histograms give a quantile of the whole
- Maximum grows with sample count, so it compares only between equal counts and repeats poorly even then
- Events waiting on many calls meet the tail of one call often, with chance `1 - p^calls` of at least one past quantile `p`

## [06]-[TOLERANCE]

- Reports above the chosen rate over a build compared with itself point at order, pairing, or load
- Tolerance comes from what an event's owner acts on, and noise decides rounds, as raising tolerance to silence noise hides real shifts of that size
- Reports print the smallest shift a run's rounds could see beside each unchanged case, as a wide limit finds nothing in any code
- Shift of a typical round can fall while a total rises, so a bill reads the ratio of summed cost beside it
- Verdicts of one host cover that host, and a claim over machines takes the interval on each machine class it names
