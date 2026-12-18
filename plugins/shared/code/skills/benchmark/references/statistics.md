# [STATISTICS]

Rounds are few, skewed, and cheap to misread, so judgment rests on ranks, exact distributions, and limits fixed before collection.

## [01]-[INTERVAL]

Paired rounds give one log ratio each. Typical shift is the median of their pairwise means, which one stalled round barely moves. Its interval cuts those sorted means where a signed-rank distribution leaves `alpha / 2` on each side, over per-round medians in `base` and `head`:

```python
def shifted(base: NDArray[np.float64], head: NDArray[np.float64], alpha: float, /) -> tuple[float, float, float] | None:
    ratios = np.log(head / base)
    means = np.sort(np.add.outer(ratios, ratios)[np.triu_indices(len(ratios))] / 2)
    sums = reduce(np.convolve, (np.array([1.0, *[0.0] * (rank - 1), 1.0]) for rank in range(1, len(ratios) + 1)))
    cut = int(np.searchsorted(np.cumsum(sums) / sums.sum(), alpha / 2, side="right"))
    return (float(means[cut - 1]), float(np.median(means)), float(means[-cut])) if cut else None
```

- `sums` counts sign assignments giving each rank sum, as each rank enters the sum or stays out, so each cut is exact at any round count
- `None` means too few rounds for `alpha`, where no arrangement of signs is rare enough to exclude anything
- Limits are log ratios, judged against log tolerance, and `math.expm1` turns them into relative change for a report
- Rounds with equal medians hold a ratio of zero and stay in the means, and a rank test drops them from its ranks, losing their evidence
- Many equal medians point at a clock step, and longer batches separate them
- Normal approximations understate rare outcomes at small round counts, and serve past the point where exact counting costs anything

## [02]-[SPREAD]

Cost varies between calls, between processes, and between builds of one source, and only repetition at a level averages that level out. With `p` processes of `i` iterations, variance of the mean is:

```text
between² / p + within² / (p · i)
```

- Iterations shrink the second term alone, and process count sets a limit more iterations never pass
- Best iteration count per process is `√(start / iteration · within² / between²)`, `start` being time a process spends before its first sample
- Builds that vary through link order or code placement need rounds over rebuilt binaries, as every process of one binary shares its placement
- Serial dependence inside a process (clock drift, heap growth) makes iterations agree more than independent ones, so their own interval is too narrow

Wide spread takes its cause before more rounds:

| [INDEX] | [SERIES_SHAPE]            | [CAUSE]                                         | [CHANGE]                                           |
| :-----: | :------------------------ | :---------------------------------------------- | :------------------------------------------------- |
|  [01]   | Falling, then level       | Warmup inside the series                        | Start moved to the level part                      |
|  [02]   | Rising                    | Heat, growing heap, or state kept between calls | State rebuilt per batch, cooler clock policy       |
|  [03]   | Split levels in a process | Core type, clock step, or code compiled again   | Core class fixed, longer warmup                    |
|  [04]   | Split levels by process   | Layout or hash seed                             | More rounds, as each process is one draw           |
|  [05]   | Regular spikes            | Collector or timer                              | Kept when own allocation causes it, longer samples |
|  [06]   | Few distinct values       | Clock step                                      | Larger batch                                       |

## [03]-[COUNTS]

Sampled counts come from separate groups of fresh processes with no pairing, as a stored record has no partner round:
- Rank sum test counts (record, run) pairs with a higher run value, a tie counting half
- Typical shift is the median of all differences between a run value and a record value, with limits cut from them once sorted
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
- Total over a suite is a geometric mean of ratios, and an arithmetic mean of ratios changes its winner with the choice of base

## [05]-[TAILS]

- Quantiles take one estimate per round, and rounds pair them as they pair medians
- Share of calls past a quantile moves in steps of one call, so a round of `n` calls places `p` with error near `√(p(1 - p) / n)` of rank
- Quantiles of batches, windows, or hosts have no meaningful average, and merged raw values or histograms give a quantile of the whole
- Maximum grows with sample count, so it compares only between equal counts and repeats poorly even then
- Events waiting on many calls meet the tail of one call often, with chance `1 - p^calls` of at least one past quantile `p`

## [06]-[TOLERANCE]

- Builds compared with themselves in a full session read unchanged at the chosen rate, and more reports point at order, pairing, or load
- Tolerance comes from what an event's owner acts on, and noise decides rounds, as raising tolerance to silence noise hides real shifts of that size
- Verdicts of one host cover that host, and a claim over machines takes the interval on each machine class it names
