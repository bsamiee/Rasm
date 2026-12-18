# [EVALUATION]

Cases are judged by what they decide before how precisely they measure, as better statistics leave a wrong question wrong. Reading alone settles most cases, and each finding holds its site, its sign, and one verdict, with the tree left as it was:

| [INDEX] | [VERDICT] | [GIVEN_TO]                                              |
| :-----: | :-------- | :------------------------------------------------------ |
|  [01]   | Keep      | Case answering every question below                     |
|  [02]   | Delete    | Case, helper, record, or setting no decision reads      |
|  [03]   | Move      | Count or growth promise a test states exactly           |
|  [04]   | Rebuild   | Case with a decision and a fault in one named part      |
|  [05]   | Write     | Event somebody waits on with no case over its operation |

## [01]-[ORDER]

Questions run from cheapest to dearest, and a case stops at its first failure:
1. Waits: list events somebody waits on before opening the suite, as a list made after it repeats its gaps
2. Decision: name the change each case accepts or rejects, from its history and from commits citing its result
3. Subject: follow the timed call to the code it runs, as a case name and its call often part
4. Answer: hold an empty, an input-returned, a repeated, and a half result against its check
5. Bound: find the direction and amount its assertion can fail by, beside the edit named for it
6. Input: trace where values, sizes, and order come from, and which quantity grows
7. Method: read region, rounds, comparison, and record
8. Fault: apply the named edit in a throwaway checkout, a case staying green taking Rebuild
9. Overlap: cases red under the same faults keep the cheapest one

History and text searches list candidates that a read then settles:

```bash
git log --format='%h %ad %s' --date=short -- "${suite}" "${records}"
git log -i -G 'skip|retr(y|ies)|toleran|threshold' --format='%h %s' -- "${suite}" "${support}"
rg -n 'performance\.now|hrtime|perf_counter|Instant::now|steady_clock|Stopwatch|nanoTime|ContinuousClock' "${suite}" "${support}"
rg -n -i 'load_?avg|thermal|cpu_?(count|model|freq)|sysctl|free_?mem|sleep' "${suite}" "${support}"
rg -n -i '(slower|greater)_?than|(min|lower)_?(bound|exponent)|is_?(ok|truthy|not_?empty)' "${suite}" "${support}"
```

- History with no commit moved by a result shows a suite nobody decides by, and its decision is sought before any other fault
- Skips, retries, and rising tolerances mark alarms people stopped trusting, each hiding a cause
- Clock reads outside a runner's timing hook mark hand timers, machine reads mark probes, and lower bounds mark checks no slowdown reaches

## [02]-[SUBJECT]

Content that decides nothing goes whole, however well it measures:

| [INDEX] | [FOUND]                                                                | [VERDICT]                                 |
| :-----: | :--------------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Getter, constant, or forwarding call                                   | Delete                                    |
|  [02]   | Package or engine called as any user calls it                          | Delete, own use measured in its operation |
|  [03]   | Race with a known winner (hash lookup against linear scan)             | Delete                                    |
|  [04]   | Rival forms after a choice was made (`fast`, `new`, `v2`, vendor name) | Delete, losing form included              |
|  [05]   | Comparison with both sides reaching one code path                      | Delete                                    |
|  [06]   | Cached call beside a fresh one, proving a cache is faster              | Delete, hits counted in a test            |
|  [07]   | Operation no profile of a waited event shows                           | Delete                                    |
|  [08]   | Case red or skipped in every run                                       | Delete, or Write where its event is real  |
|  [09]   | Throughput beside the latency it inverts                               | Delete one                                |
|  [10]   | Regimes moving together under every change                             | Delete all but the cheapest               |

## [03]-[MEASUREMENT]

Cases with a real decision often time something beside it:

| [INDEX] | [FOUND]                                                             | [MEASURED_INSTEAD]                   | [VERDICT]          |
| :-----: | :------------------------------------------------------------------ | :----------------------------------- | :----------------- |
|  [01]   | Setup, file reads, random values, hashing, or checks between clocks | Harness                              | Rebuild region     |
|  [02]   | Name promising more than its call (`display` timing an insert)      | Part of the event                    | Rebuild region     |
|  [03]   | Mutating operation over input built once                            | Work on an already finished input    | Rebuild workload   |
|  [04]   | Results dropped, or summed over one repeated input                  | Merged or deleted work               | Rebuild region     |
|  [05]   | Time near one clock step, or under a copy of the same bytes         | Nothing                              | Rebuild region     |
|  [06]   | One literal key, one repeated array, uniform random values          | Predictor and warm cache             | Rebuild workload   |
|  [07]   | Sizes that are separate files, or grow a quantity no loop reads     | Content differences                  | Rebuild workload   |
|  [08]   | Largest size below the largest production input                     | Fixed cost                           | Rebuild workload   |
|  [09]   | Input read from the live source tree                                | Every commit's edits                 | Rebuild workload   |
|  [10]   | Number of calls, queries, or copies inferred from time              | Clock noise over an exact fact       | Move               |
|  [11]   | Cost divided by bytes read, calls made, or instructions run         | Ratio that improves as waste grows   | Rebuild metric     |
|  [12]   | Peak divided by iterations, or a leak read from one reading         | Allocator arenas and caches          | Rebuild metric     |
|  [13]   | First run on one side, warmed run on the other                      | Run order                            | Rebuild comparison |
|  [14]   | Functions timed apart, with no case over the request calling them   | Parts with their repetition left out | Write the request  |

## [04]-[CHECKS]

Green cases that no fault turns red are worse than none, as readers take them for coverage:

| [INDEX] | [FOUND]                                                             | [PASSES_WITH]                      | [VERDICT]          |
| :-----: | :------------------------------------------------------------------ | :--------------------------------- | :----------------- |
|  [01]   | No assertion on output                                              | Deleted work                       | Rebuild check      |
|  [02]   | Length, type, non-empty, minimum, or file signature alone           | Lazy answer of the right shape     | Rebuild check      |
|  [03]   | Expected value from measured code, its earlier run, or a rival form | Shared wrong answer                | Rebuild check      |
|  [04]   | Last result of a batch checked alone                                | Wrong answer anywhere before it    | Rebuild check      |
|  [05]   | Growth bounded from below (`larger is slower`)                      | Every worse algorithm              | Rebuild bound      |
|  [06]   | Growth read over 2 sizes, or over cases differing in no size        | Any order                          | Rebuild workload   |
|  [07]   | Tolerance wider than the named edit's effect                        | That edit                          | Rebuild comparison |
|  [08]   | Pair of means, or fewer rounds than a test needs                    | Luck, or nothing ever significant  | Rebuild comparison |
|  [09]   | Zero, negative, clamped, or absent reading counted as a value       | Broken instrument                  | Rebuild harness    |
|  [10]   | Failed or filtered case left out of a report                        | Operation that stopped working     | Rebuild harness    |
|  [11]   | Assertion in teardown, caught error, or a runner's printed warning  | Failure with no case name          | Rebuild check      |
|  [12]   | Retry until one attempt passes                                      | Regression smaller than noise      | Rebuild comparison |
|  [13]   | Smoke run of one sample reported as a speed result                  | Any speed                          | Delete its claim   |
|  [14]   | Check or bound reached in timed mode alone                          | Any answer in every quick run      | Rebuild check      |
|  [15]   | Red and green on one commit, with no cause on record                | Noise, or state kept between cases | Rebuild comparison |

## [05]-[HARNESS]

Harness, case model, comparison, and runner code take a verdict by the job they do and the misuse they rule out.

### [05.1]-[HAND_CODE]

Read the runner's members, its packages, and kernel interfaces at the installed release for each job the harness performs:

| [INDEX] | [FOUND]                                                                 | [VERDICT]                                           |
| :-----: | :---------------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Clock pair, warmup loop, or batch calibration written by hand           | Delete, runner's own called                         |
|  [02]   | Mean, deviation, test, or interval computed in a suite                  | Delete, one comparison over a statistics package    |
|  [03]   | Parse of a runner's printed table                                       | Delete, structured output read                      |
|  [04]   | Wrapper around a runner member, adding a name or a default              | Delete, member called                               |
|  [05]   | Memory or CPU polled from a process on a timer                          | Delete, kernel accounting of the exited child read  |
|  [06]   | Load, heat, free memory, or core model read to accept or annotate a run | Delete, condition set by the run or alternated away |
|  [07]   | Sleep, cool-down, or wait for an idle machine between cases             | Delete, builds alternated                           |
|  [08]   | Machine facts written beside results with no comparison keyed on them   | Delete                                              |
|  [09]   | Option, metric, or reporter no case or decision reads                   | Delete                                              |

Hand code a verdict keeps is reported with its job and the runner members that lack it.

### [05.2]-[SHAPE]

| [INDEX] | [FOUND]                                                         | [PERMITS]                         | [VERDICT]                    |
| :-----: | :-------------------------------------------------------------- | :-------------------------------- | :--------------------------- |
|  [01]   | Type or interface no case or sample is checked against          | Any shape                         | Delete, or Rebuild if read   |
|  [02]   | Loose functions gathered into an object to look like one export | Steps left out or reordered       | Rebuild                      |
|  [03]   | Overload, mode, or flag per runner, metric, or kind of call     | Variants measuring one case apart | Rebuild                      |
|  [04]   | Guard against input a signature can refuse (one size, no check) | Fault found after a session ran   | Rebuild                      |
|  [05]   | Comparison or growth helper handed one case                     | Green with nothing compared       | Rebuild                      |
|  [06]   | Same steps written around a harness call in every suite         | One suite skipping a step         | Rebuild                      |
|  [07]   | Case model, input builder, or digest copied per suite           | Copies drifting apart             | Rebuild                      |
|  [08]   | Harness code moved, nested, or split, and called rebuilt        | Same fault at a new path          | Verdict held before the move |

### [05.3]-[TRUST]

| [INDEX] | [FOUND]                                                         | [VERDICT]                                             |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Harness never run on work of known cost                         | Rebuild, results taken through it set aside           |
|  [02]   | Suites agreeing, offered as proof of the harness they share     | Same verdict, as one fault biases all of them one way |
|  [03]   | Every case's closure run through one call site of a JIT runtime | Rebuild, process per case                             |

## [06]-[RECORDS]

| [INDEX] | [FOUND]                                                         | [VERDICT]                                          |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------- |
|  [01]   | Comparison with no record on disk, passing or failing every run | Rebuild with a record, or Delete the comparison    |
|  [02]   | Stored time judged across sessions                              | Delete, both builds run in one session             |
|  [03]   | Record every run overwrites                                     | Rebuild, as each small loss becomes the new normal |
|  [04]   | Record keyed without toolchain, machine class, or input         | Rebuild key                                        |
|  [05]   | Row naming no current case                                      | Delete                                             |
|  [06]   | Limit set in a runner and again in the tool judging it          | Delete the runner's                                |
|  [07]   | Tolerance raised in the change that turned a case red           | Rebuild, cause of its spread found                 |
|  [08]   | Ledger, dashboard, or report with no reader                     | Delete                                             |

## [07]-[LAYOUT]

| [INDEX] | [FOUND]                                                        | [VERDICT]                                  |
| :-----: | :------------------------------------------------------------- | :----------------------------------------- |
|  [01]   | Suite following source files, a case for whatever each exports | Delete cases no event waits on             |
|  [02]   | Cases of one operation parted by runner or metric              | Rebuild, operation's cases together        |
|  [03]   | File holding unrelated subjects                                | Rebuild, each subject in its own           |
|  [04]   | Sizes as words (`small`, `large`), which change meaning        | Rebuild name with quantity and unit        |
|  [05]   | Name holding a date, machine, batch count, or implementation   | Rebuild name                               |
|  [06]   | One id on more than one case, merging their histories          | Rebuild names, duplicates refused at start |
|  [07]   | Quantity under more than one name, or a name with no unit      | Rebuild, one name                          |
|  [08]   | Inputs of every case built when one case runs                  | Rebuild fixtures                           |

## [08]-[GAPS]

Costs somebody waits on leave signs outside the suite:
- Entry points: each command, request handler, screen, and scheduled job is an event, its largest real input found in logs or stored data
- Reports: issues and fix commits naming slow, hang, freeze, timeout, or out of memory hold an input that broke the code once
- Limits: timeouts, retries, page sizes, and memory caps in configuration mark places where cost reached somebody
- Repetition: a query, spawn, parse, or whole-list scan inside a loop over user data has growth no small fixture shows
- Special forms: a cache, index, pool, fast path, or parallel branch with no measurement of its win is a cost taken on trust
- Writes and starts: first call, cold cache, save, and shutdown are waited on and rarely measured beside warm reads

Events with no case over them, or over a request holding them, take Write with event, operation, and largest input, longest total wait first.
