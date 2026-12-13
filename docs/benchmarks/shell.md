# [SHELL_BENCHMARKS]

Guide to process-level benchmarks of published commands, of hooks agents run per event, and of jq programs CI runs: tools, layout, workloads, measurements, Nx integration, and patterns.

## [01]-[PACKAGES]

`hyperfine` measures every gated row, and other tools explain a regression it reports:

| [INDEX] | [TOOL]                 | [ROLE]                        | [MEMBERS]                                                          |
| :-----: | :--------------------- | :---------------------------- | :----------------------------------------------------------------- |
|  [01]   | `hyperfine`            | Runs, statistics, raw export  | `--metrics`, `-N`, `--runs`, `--setup`, `--prepare`, `-L`, `--env` |
|  [02]   | `/usr/bin/time -l`     | Peak footprint on macOS       | `peak memory footprint`, page faults, context switches             |
|  [03]   | `perf stat`            | Linux events beyond hyperfine | `-e <event>:u`, `-r`, `-j`, multiplexing shares                    |
|  [04]   | `python -X importtime` | Python import attribution     | Self and cumulative microseconds per module                        |
|  [05]   | `zsh-bench`            | Interactive zsh latencies     | `first_prompt_lag_ms`, `first_command_lag_ms`, `command_lag_ms`    |
|  [06]   | `jq`                   | Engine CI runs                | `-L`, `--slurpfile`, module `include`, data `import`               |

`hyperfine` facts the rows depend on:
- Commands run without a shell by default (`--shell=none`, `-N`), and `-S` or `--shell=<cmd>` opts into one for pipelines and redirection
- Hardware counters exist in raw mode alone: `--metrics` naming a counter beside `-S` fails at option parsing, and shell runs never open counters
- With a shell, hyperfine times `<shell> -c ""` 50 times and subtracts the mean from wall, user, and system time
- `--setup` runs once per benchmark, `--prepare` and `--conclude` around each run, `--cleanup` last, each in the platform shell and untimed
- `--prepare` and `--conclude` read `$HYPERFINE_ITERATION`, a run index in timed runs and `warmup-<i>` in warmups
- Each child gets `HYPERFINE_RANDOMIZED_ENVIRONMENT_OFFSET`, which moves its stack against alignment bias
- Without `--runs`, run count is the larger of `--min-runs` (10) and the runs fitting 3 seconds, capped by `--max-runs`
- `-L` and `-P` expand every combination, and `{name}` placeholders reach commands, `--setup`, `--env` values, and `--command-name`
- `--command-name` appears once or once per expanded benchmark, and an unnamed result exports an empty `name`
- `--env` takes space-separated assignments with shell-style quoting and no expansion, once for all commands or once per command
- `--output=null` (default) lets programs detect `/dev/null`, `pipe` drains a pipe, `<file>` keeps output, and `--input <file>` feeds stdin
- `--export-json` writes schema version 2, one `results[].measurements[]` row per timed run with `exit_code`, warmups excluded
- Export values use base units: times in seconds, `memory_peak_resident` in bytes, counters unitless with no `unit` field
- JSON holds every collected metric whatever `--metrics` selects; a counter named in `--metrics` that a host cannot read fails the run
- `--metrics=all` drops unreadable metrics silently, so gated rows name their metrics and fail loudly on a host without counters
- No option widens or narrows process scope: macOS counters stay per process, Linux counters stay per tree, as `[04]` states

Rejected tools:

| [INDEX] | [TOOL]                              | [REASON]                                                                          |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `poop`                              | Linux alone, no export, and hyperfine opens the same unscaled `perf_event` group  |
|  [02]   | `perf stat -r` as gate source       | Mean and deviation per event, no per-run samples for the rank test                |
|  [03]   | Shell `time`, `TIMEFORMAT` loops    | One sample per loop, no warmup, export, or counters                               |
|  [04]   | `time zsh -lic exit`                | Measures exit of a shell no user runs, and diverges from first prompt lag         |
|  [05]   | `pytest-benchmark` around a process | Adds an interpreter between harness and child, and `extra_info` drops nested JSON |
|  [06]   | `gojq`                              | Identical output at higher instruction and peak RSS cost than jq                  |
|  [07]   | `jaq`                               | Binds data imports as `$name` in place of `$name::name` and defines no `IN`       |

## [02]-[LAYOUT]

One benchmark project holds every process-level suite, as the suites share one toolchain (`hyperfine`, Node) and no host:

```text
tests/benchmarks/shell/commands/   @rasm/bench-commands: published commands, hooks, and CI jq programs, headless
├── package.json                   bench target, tags, dependsOn of measured builds
├── cli.ts                         entry: shared bench CLI call with suites
├── suites.ts                      suite rows: argv, parameters, setup, prepare, oracle
└── inputs/                        recorded messages, graph snapshots, projections, generators <operation>.jq
tests/support/typescript/bench/command.ts             CommandSession: scratch folder, fixed env, hyperfine argv, oracle output
```

Project shape follows the bench layout rule, one project per build unit a host or toolchain separates, with suites as the inner axis:
- `Hyperfine`, which gate.md specifies, reads every hyperfine export of this project and of `@rasm/bench-nx`
- `CommandSession` owns the process half: scratch folder, fixed environment with `extendEnv: false`, hyperfine argv, and oracle output files
- `cli.ts` calls `BenchCli` from `@rasm/testing/bench/cli`, so the project holds its suite table alone
- Drivers stay TypeScript, as `BenchGate`, `Suite`, and `Policy` are TypeScript and Rasm manifests hold no `scripts` or `project.json`

Names inside the project:
- Benchmarks: `<subject>/<operation>` with `/<axis>=<value>` per parameter (`foundry/version`, `ci/runs/copies=16`), passed as `--command-name`
- Subjects: command or program names users type (`foundry`, `derang`, `ci`)
- Operations: subcommand, flag, or jq def measured (`version`, `initialize`, `runs`)
- Suites: one per workload kind (`startup`, `ci`), ecosystem `shell`
- Inputs: named for the protocol message or document they hold, generators `<operation>.jq`

## [03]-[WORKLOADS]

Rows measure a command a person or agent runs, with the arguments and inputs it receives in use:
- Rows exist where a command runs per event (hook, session start, CI job) or a person waits on it, with Rasm code deciding its cost
- Inputs match production shape: a recorded hook message, an MCP `initialize` exchange, an Nx graph from `nx graph --file=<path>`
- Rows measure the command as its caller starts it, and a launcher (`uv run`, a shebang wrapper) gets a second row running its child directly
- Size scans cover the real size and multiples of it (`-L copies 1,4,16`), as a complexity regression hides at the current size
- Scans pair the program with a parse row over the same input, so the program's own share and exponent read apart from decoding
- Scan oracles scale: a distinct count at k copies equals k times the count at 1, and no item repeats within one output line
- Inputs change only with a baseline reset, so a snapshot regenerates on purpose and never from the live workspace per run
- Generated inputs come from `--setup` with the scan placeholder, so generation stays outside every timed run

Output takes the place of dead-code elimination:
- Rows open with one oracle run under `--output=<file>`, checked against a specified value (manifest version, JSON-RPC `id`, state file)
- Programs under `jq` end in their real `@sh` lines, so serialization cost matches use
- Timed runs use `--output=pipe` when a program checks for `/dev/null`, else `null`
- Rows exit 0, and `-i` appears only where the measured behavior is a failure status, with that status named (`--ignore-failure=65`)

Rows run under a fixed environment: `PATH`, `HOME`, `USER`, `LC_ALL`, `UV_*`, `CARGO_HOME`, and `RUSTUP_HOME` pass through, `LANG` is `C.UTF-8`, and `TMPDIR` is the scratch folder. Setup and teardown stay outside samples: builds in `dependsOn`, the driver, or `--setup`, state resets in `--prepare` (`rm -rf <scratch>/scratch`), servers started in `--prepare` stopped in `--conclude`. Warm rows take `--warmup 3`, which fills page cache, `.pyc` files, uv's environment cache, and dyld's closure cache. Cold rows name what is cold through `--prepare` (`sudo purge` on macOS, `sync; echo 3 | sudo tee /proc/sys/vm/drop_caches` on Linux).

jq folds grow by their key expressions:
- `jq` compiles `.[k] = v`, `|=`, `+=`, and `//=` to `_assign` or `_modify`, which hold the `path(...)` generator open across `setpath`
- Key expressions leaving a backtrack point inside that path (`first`, `,`, `//`, `join`) keep the accumulator shared, so each insert copies it
- `INDEX(stream; f)` is such an assignment, so a key leaving a backtrack point makes it quadratic
- Folds bind each key with `as $key` before `.[$key] = v`, and a scan row gates an exponent near 1 between sizes

Samples follow the gate, not hyperfine's summary:
- `--runs` stays fixed per row (30 for rows under 1 s, 10 above), so sample counts match across sides and rounds
- Each round is one fresh `hyperfine` call per row, with row order reversed per round
- Hyperfine's `mean` and `stddev` decide nothing, as the gate reads per-run samples

Noise sources and their controls:

| [INDEX] | [SOURCE]                              | [HOST]   | [CONTROL]                                                                 |
| :-----: | :------------------------------------ | :------- | :------------------------------------------------------------------------ |
|  [01]   | Efficiency cores                      | `darwin` | Runs from a foreground session, never `taskpolicy -b` or a background job |
|  [02]   | First exec of a new binary            | `darwin` | Warmup runs absorb signature and policy checks                            |
|  [03]   | Spotlight, Time Machine               | `darwin` | Inputs under gitignored `.artifacts/`, runs outside backup windows        |
|  [04]   | Environment size, stack alignment     | Both     | `extendEnv: false` with the fixed env, hyperfine's random offset          |
|  [05]   | Concurrent builds, Nx daemon, indexes | Both     | `parallelism: false`, no other Nx run, editors' language servers idle     |
|  [06]   | Hosted x86-64 guests without a PMU    | `linux`  | `smoke` there, counts on hosted arm64                                     |

## [04]-[MEASUREMENTS]

`hyperfine` collects every `Suite` metric under its own name, and the reader renames `time_wall_clock`, `time_cpu`, `memory_peak_resident`, and `cpu_cycles`:

| [INDEX] | [METRIC]                        | [SOURCE]                                        | [SCOPE]                            | [CLASS]         |
| :-----: | :------------------------------ | :---------------------------------------------- | :--------------------------------- | :-------------- |
|  [01]   | `wall_ns`                       | `time_wall_clock`, monotonic clock around spawn | Until the spawned process exits    | Timing          |
|  [02]   | `cpu_ns`                        | `time_cpu`, `wait4` user and system time        | Process and its reaped descendants | Timing          |
|  [03]   | `resident_peak_bytes`           | `memory_peak_resident`, `wait4` `ru_maxrss`     | Largest of those processes         | Sampled         |
|  [04]   | `instructions`, `cycles`        | `proc_pid_rusage` on `darwin`                   | Spawned process, user and kernel   | Sampled, timing |
|  [05]   | `instructions`, `cycles`        | Inherited `perf_event` on `linux`               | Process tree, user mode            | Sampled, timing |
|  [06]   | `cache_misses`, `branch_misses` | Inherited `perf_event` on `linux`               | Process tree, user mode            | Sampled         |

Scope rules:
- `proc_pid_rusage` reads `ri_instructions` and `ri_cycles` from the unreaped zombie, so a row through `uv run` or `sh -c` counts the launcher alone
- `RUSAGE_INFO_V4`, the version hyperfine reads, lacks `ri_pcycles`, so hyperfine rows record no `p_core_ratio`
- Descendants enter `cpu_ns`, `resident_peak_bytes`, and Linux counters only once their parent waits for them, so daemonized children drop out
- Linux counters are enabled on exec, inherited by children, read without multiplexing scale, and readable with `perf_event_paranoid` at 2 or below
- Linux `ru_maxrss` starts from hyperfine's own peak through `posix_spawn`, so a command below hyperfine's resident size reports hyperfine's value
- Memory rows gate on macOS, or on Linux only for commands well above hyperfine's own resident size
- Docker's default seccomp profile refuses `perf_event_open` without `CAP_PERFMON`, so containers lose every counter row

Measurements outside the gate:
- `/usr/bin/time -l <cmd>` prints `peak memory footprint`, the figure memory pressure and jetsam read, which hyperfine never collects
- `perf stat -e instructions:u,cycles:u,L1-dcache-load-misses:u -r 10 <cmd>` reads events hyperfine lacks, with multiplexing shares
- `python -X importtime -c 'import <module>'` attributes Python startup per module, written by profile mode beside the export
- `zsh-bench --iters 16` reads interactive zsh latencies through a virtual terminal, the measurement Forge owns for shell init
- `strace -c -f` or `dtruss -c` counts forks and syscalls, as fork avoidance in Bash is structural and needs a count, not a timing

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`package.json` declares `bench` with `nx:run-commands`, as `@rasm/bench-nx` does:
- Options: `command: node {projectRoot}/cli.ts`, `cache: false`, `parallelism: false`
- Configurations: `update` (`--mode=update`), `paired` (`--mode=paired`), `profile` (`--mode=profile`), `smoke` (`--mode=smoke`)
- `dependsOn` names builds of measured commands (`{ "projects": ["<command>"], "target": "build" }` rows) beside `"..."`
- Tags: `bench:headless`, with `metadata.technologies` naming the measured toolchains

| [INDEX] | [RUN]                                      | [EFFECT]                                                        | [RECORDS]                |
| :-----: | :----------------------------------------- | :-------------------------------------------------------------- | :----------------------- |
|  [01]   | `nx bench @rasm/bench-commands`            | Oracle run, count rounds compared with the stored baseline      | Ledger rows              |
|  [02]   | `nx bench @rasm/bench-commands -c smoke`   | Each row once with `--runs=1` and its oracle, no gate           | Nothing                  |
|  [03]   | `nx bench @rasm/bench-commands -c update`  | Count rounds recorded as baseline through the ratchet           | Baseline                 |
|  [04]   | `nx bench @rasm/bench-commands -c paired`  | Oracle run, merge-base and head rounds alternating              | Ledger rows              |
|  [05]   | `nx bench @rasm/bench-commands -c profile` | One run per row with `-X importtime` or `perf record` artifacts | Profiles in `.artifacts` |

Default runs gate `instructions` and `resident_peak_bytes` as sampled counts, and Linux rows gate `cache_misses` and `branch_misses` the same way. `wall_ns`, `cpu_ns`, and `cycles` compare under `-c paired` alone. Rounds per side satisfy `2 / C(2r, r) < alpha / m` for m sampled series, and the driver computes r and the pair count from the row list before measuring, as 3 rounds give a smallest p of 0.1. Hyperfine rows take the gate's process floor and `minDeltaRatio`, and harnesses pass no thresholds.

Raw samples reach the gate through one path:
1. `hyperfine --export-json=-` writes schema version 2, which `Hyperfine.entries` decodes
2. Driver rounds merge into `rounds`, and a round whose metric set differs fails the suite
3. `BenchGate.open({ ecosystem: 'shell', suite: <suite>, ... })` validates the `Suite` and calls the gate

Paired runs:
- Driver writes `git archive <base>` into `.artifacts/bench/paired/<sha>/` and builds each measured command there
- Python commands install in the base tree through `uv sync --locked --offline`
- Rows of `jq` programs read their modules from the base tree through `-L`, and both sides read head inputs, so a pair differs in measured code alone
- One round is one fresh `hyperfine` call per side and row, each row's value the median of its `--runs`
- Rounds run in ABBA order, and pairs with differing row lists or `--runs` are refused
- Pairs number `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` for m timed series in the suite, per gate.md [03]

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                              |
| :-----: | :---------------------------- | :------------------------------------------------------------ |
|  [01]   | Hosted `ubuntu-26.04`, x86-64 | `smoke`                                                       |
|  [02]   | Hosted `ubuntu-26.04-arm`     | Default run of suite `ci`, `instructions` of the process tree |
|  [03]   | Owner's Mac, `macbook-hosts`  | `paired`, default run of suite `startup`                      |

Shell suites need no `bench:host` tag, as every measured command runs without an application process.

## [06]-[PATTERNS]

Scan rows hold a generated input per size from `--setup`, the program's real call, and one name per expansion. `<rasm>` is the workspace root, `<plan>` a recorded argument of the caller, and the parse row is a second call with the same `--setup` reading `jq '.graph.nodes | length' graph-{copies}.json`, as `--command-name` counts once or once per expanded benchmark:

```bash
hyperfine -N --warmup 3 --runs 10 --export-json=- --metrics time_wall_clock,time_cpu,memory_peak_resident,instructions,cpu_cycles \
    -L copies 1,4,16 \
    --setup "jq -c --argjson k {copies} -f inputs/scale.jq inputs/graph.json >graph-{copies}.json && jq -c -f inputs/affected.jq graph-{copies}.json >affected-{copies}.json" \
    --env "NX_PLAN='$(<inputs/<plan>.json)' RUNNER_OS=Linux RUNNER_TEMP=<scratch>" \
    --command-name 'ci/runs/plan=<plan>/copies={copies}' \
    "jq -r -L <rasm>/.github --slurpfile affected affected-{copies}.json 'include \"ci\"; runs(\$ENV.NX_PLAN | fromjson; \$affected[0].affected | keys_unsorted; \"\")' graph-{copies}.json"
```

`scale.jq` scales a graph snapshot by copies with renamed projects, binding each key before the insert:

```jq
def renamed($i): (.name, .data.name) |= "\(.)-\($i)";
.graph.nodes |= ([.[]] as $nodes | reduce (range($k) as $i | $nodes[] | renamed($i)) as $n ({}; setpath([$n.name]; $n)))
```

Scaling exponents between adjacent sizes read from the export, pairs as `transpose` over shifted slices:

```jq
[.results[] | select(.name | startswith("ci/runs/")) | {n: (.parameters.copies.value | tonumber), i: .summary.instructions.median}]
| sort_by(.n)
| [.[:-1], .[1:]] | transpose
| map({from: .[0].n, to: .[1].n, exponent: ((.[1].i / .[0].i | log) / (.[1].n / .[0].n | log))})
```

Engine decisions separate startup from evaluation and compare output before cost, as `jaq`'s `bench.sh` does with its `empty` row:

```bash
hyperfine -N --warmup 3 --runs 30 -L engine jq,gojq --command-name 'engine/empty/engine={engine}' '{engine} -n empty'
for engine in jq gojq jaq; do diff <(${engine} -r -L <rasm>/.github <args> '<program>' <input>) <expected> || echo "${engine}: refused"; done
```

Anti-patterns and their rebuilds:

| [INDEX] | [ANTI_PATTERN]                                          | [REBUILD]                                                                    |
| :-----: | :------------------------------------------------------ | :--------------------------------------------------------------------------- |
|  [01]   | One size at the current input                           | `-L` scan over real size and multiples, exponent read between sizes          |
|  [02]   | `bash -c '<cmd>'` around a measured command             | `-N` with the argv, `--setup` or `--prepare` for shell steps                 |
|  [03]   | Timing without checking output                          | Oracle run with `--output=<file>` against a specified value                  |
|  [04]   | Benchmark of a Bash idiom (`${ ;}` against `$(...)`)    | Fork count from `strace -c -f` or `dtruss`, as the claim is structural       |
|  [05]   | Rows for glue (codegen, signing, release steps)         | No row, as network, compilers, and signing tools own their time              |
|  [06]   | Engine comparison on a program one engine rejects       | Portability check first, refused engines recorded with the missing builtin   |
|  [07]   | Timed rows on hosted runners                            | `smoke` or counts there, `paired` on owner's Mac                             |
|  [08]   | Instructions read through `uv run` or a shebang wrapper | Second row running the interpreter directly                                  |
|  [09]   | Live workspace graph as input                           | Committed snapshot, regenerated with a baseline reset                        |
|  [10]   | `--metrics=all` on a gated row                          | Named metrics, so a host without counters fails in place of losing a series  |
|  [11]   | `--min-runs` with hyperfine's 3 s rule                  | Fixed `--runs`, so sample counts match across sides and rounds               |
|  [12]   | Program row without its parse row                       | Parse row over the same input, read as the program's floor                   |
|  [13]   | Inherited shell environment                             | Fixed environment with `extendEnv: false` and `TMPDIR` in the scratch folder |
