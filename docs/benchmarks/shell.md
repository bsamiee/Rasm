# [SHELL_BENCHMARKS]

Process-level benchmarks of command-line programs Rasm publishes, of hooks agents run per event, and of jq programs CI runs: packages, layout, workloads, measurements, Nx and ledger integration, patterns, and the benchmark list the rebuild follows.

## [01]-[PACKAGES]

`hyperfine` 2 measures every gated row, and other tools explain a regression it reports:

| [INDEX] | [TOOL]                  | [ROLE]                        | [MEMBERS]                                                          |
| :-----: | :---------------------- | :---------------------------- | :----------------------------------------------------------------- |
|  [01]   | `hyperfine` 2           | Runs, statistics, raw export  | `--metrics`, `-N`, `--runs`, `--setup`, `--prepare`, `-L`, `--env` |
|  [02]   | `/usr/bin/time -l`      | Single-run rusage on macOS    | `peak memory footprint`, page faults, context switches             |
|  [03]   | `perf stat`             | Linux events beyond hyperfine | `-e <event>:u`, `-r`, `-j`, multiplexing ratios                    |
|  [04]   | `python -X importtime`  | Python CLI import attribution | Self and cumulative microseconds per module                        |
|  [05]   | `zsh-bench`             | Interactive zsh latencies     | `first_prompt_lag_ms`, `first_command_lag_ms`, `command_lag_ms`    |
|  [06]   | `jq` 1.8, `gojq`, `jaq` | Engines a jq program runs on  | `-n`, `--slurpfile`, `-L`, module `include`                        |

`hyperfine` 2 facts the rows depend on:
- Commands run without a shell by default (`--shell=none`, `-N`), and `-S` or `--shell=<cmd>` opts into one for pipelines and redirection
- With a shell, hyperfine times `<shell> -c ""` 50 times and subtracts the mean from wall, user, and system time alone, never from memory or counters
- Below 5 ms per run it warns that shell calibration limits accuracy, which `-N` removes
- `--setup` runs once per benchmark, `--prepare` and `--conclude` around each run, `--cleanup` last, each in a shell and untimed
- `--prepare` and `--conclude` read `$HYPERFINE_ITERATION`, and each child gets `HYPERFINE_RANDOMIZED_ENVIRONMENT_OFFSET` against alignment bias
- Without `--runs`, run count is the larger of `--min-runs` (10) and the runs fitting 3 seconds, capped by `--max-runs`
- `-L` and `-P` expand every combination, `{name}` placeholders reach commands, `--env` values, and `--command-name`
- `--command-name` appears once or once per expanded benchmark, and an unnamed result exports an empty `name`
- `--env` parses values with shell-style quoting and no expansion, so a JSON value goes inside single quotes (`--env "PLAN='${plan}'"`)
- `--output=null` lets programs detect `/dev/null` and skip work, `--output=pipe` drains a pipe, `--input <file>` feeds stdin
- `--export-json` writes schema version 2, one `results[].measurements[]` row per run with `exit_code`
- Export values use base units: times in seconds, `memory_peak_resident` in bytes, counters unitless
- JSON holds every collected metric whatever `--metrics` selects, and omits counters a host cannot read

Rejected tools:

| [INDEX] | [TOOL]                              | [REASON]                                                                           |
| :-----: | :---------------------------------- | :--------------------------------------------------------------------------------- |
|  [01]   | `poop`                              | Linux alone, no export, and hyperfine 2 reads the same `perf_event` group unscaled |
|  [02]   | `perf stat -r` as gate source       | Mean and deviation per event, no per-run samples for the rank test                 |
|  [03]   | Shell `time`, `TIMEFORMAT` loops    | One sample per loop, no warmup, export, or counters                                |
|  [04]   | GNU `time -f %U` scripts            | User time alone, and macOS `/usr/bin/time` has no `-f`                             |
|  [05]   | `time zsh -lic exit`                | Measures exit of a shell no user runs, and diverges from first prompt lag          |
|  [06]   | `pytest-benchmark` around a process | Adds an interpreter between harness and child, and `extra_info` drops nested JSON  |

## [02]-[LAYOUT]

Each domain holds one benchmark project at `tests/benchmarks/shell/<domain>/`, named `@rasm/bench-<domain>`, with a TypeScript driver and the inputs its commands read:

```text
tests/benchmarks/shell/
├── startup/                     @rasm/bench-startup: cold start of published commands and hooks, headless
│   ├── package.json             nx bench target, tags, dependsOn of measured builds
│   ├── cli.ts                   entry: mode flag, BenchGate per suite
│   ├── suites.ts                rows: argv, parameters, setup, prepare, oracle, budgets
│   └── inputs/                  initialize.jsonl, pre-invocation.json
└── ci/                          @rasm/bench-ci: .github/ci.jq over Nx graphs, headless
    ├── package.json
    ├── cli.ts
    ├── suites.ts
    └── inputs/                  graph.json snapshot, graph.jq scaler, plan-<row>.json
libs/typescript/developer/nx/benchmark/hyperfine.ts   Hyperfine: schema 2 export into Suite benchmarks
tests/support/typescript/bench/command.ts             Command session: scratch dirs, scrubbed env, hyperfine argv, oracle output
```

`Hyperfine` sits beside `Pytest` as the second raw-export reader, and `tests/benchmarks/typescript/nx/session.ts` drops its local `Measurements` schema for it. `command.ts` generalizes `NxSession.measure` (temporary data directory, `extendEnv: false`, `--output=<file>` for the oracle run) for every process harness. Drivers stay TypeScript because `BenchGate`, `Suite`, and `Policy` are TypeScript and Rasm manifests hold no `scripts` or `project.json`.

Names inside a project:
- Benchmarks: `<subject>/<operation>` with `/<axis>=<value>` per parameter (`foundry/version`, `ci/runs/copies=16`), passed as `--command-name`
- Subjects: command or program names users type (`foundry`, `derang`, `orchestrate-guard`, `ci`)
- Operations: subcommand, flag, or jq def measured (`version`, `initialize`, `runs`)
- Suites: one per domain (`startup`, `ci`), ecosystem `shell`
- Inputs: named for the protocol message or document they hold, generators `<document>.jq`
- Configurations: `smoke`, `update`, `profile`, as `@rasm/bench-nx` declares

## [03]-[WORKLOADS]

Rows measure a command a person or agent runs, with the arguments and inputs it receives in use:
- Rows exist where a command runs per event (hook, session start, CI job) or a person waits on it, with Rasm code deciding its cost
- Inputs match production shape: a recorded hook message, an MCP `initialize` exchange, an Nx graph projected from `nx graph --file=stdout`
- Size scans cover the real size and multiples of it (`-L copies 1,4,16`), as a complexity regression hides at today's size
- Inputs change only with a baseline reset, so a snapshot regenerates on purpose and never from the live workspace per run
- Generated inputs come from `--setup` with the scan placeholder, so generation stays outside every timed run

Output takes the place of dead-code elimination:
- Rows open with one oracle run under `--output=<file>`, checked against a specified value (manifest version, JSON-RPC `id`, state file)
- Programs under `jq` end in their real `@sh` lines, or `| length` where the consumer reads one value, so serialization cost matches use
- Timed runs use `--output=pipe` when a program checks for `/dev/null`, else `null`
- Rows exit 0, and `-i` appears only where the measured behavior is a failure status, with that status named (`--ignore-failure=65`)

Setup and teardown stay outside samples: builds in `dependsOn` or `--setup`, state resets in `--prepare` (`rm -rf <dir>/scratch`), servers started in `--prepare` stopped in `--conclude`. Warm rows take `--warmup 3`, which fills page cache, `.pyc` files, uv's environment cache, and dyld's closure cache. Cold rows name what is cold through `--prepare` (`sudo purge` on macOS, `sync; echo 3 | sudo tee /proc/sys/vm/drop_caches` on Linux).

Statistics follow the gate, not hyperfine's summary:
- `--runs` stays fixed per row (30 for rows under 1 s, 10 above), so sample counts match across baseline and candidate
- Drivers run 3 rounds per suite, each a fresh `hyperfine` call with benchmark order reversed per round, and record them as `rounds`
- `Policy` compares rounds by bootstrap of median deltas and pooled samples by Mann-Whitney U, which hyperfine's `stddev` replaces nowhere

Noise sources and their controls:

| [INDEX] | [SOURCE]                              | [HOST]   | [CONTROL]                                                                 |
| :-----: | :------------------------------------ | :------- | :------------------------------------------------------------------------ |
|  [01]   | Efficiency cores                      | `darwin` | Runs from a foreground session, never `taskpolicy -b` or a background job |
|  [02]   | Thermal and Low Power Mode            | `darwin` | AC power, `pmset -g therm` clear, Low Power Mode off                      |
|  [03]   | First exec of a new binary            | `darwin` | Warmup runs absorb signature and policy checks                            |
|  [04]   | Spotlight, Time Machine               | `darwin` | Inputs under gitignored `.artifacts/`, runs outside backup windows        |
|  [05]   | Frequency scaling, turbo              | `linux`  | `performance` governor, turbo off on a dedicated host                     |
|  [06]   | Scheduler migration                   | `linux`  | `taskset -c <cpu> hyperfine ...`, children inheriting affinity            |
|  [07]   | Environment size, stack alignment     | Both     | `extendEnv: false` with a fixed env, hyperfine's random offset            |
|  [08]   | Concurrent builds, Nx daemon, indexes | Both     | `parallelism: false`, no other Nx run, editors' language servers idle     |
|  [09]   | Shared CI runners                     | `linux`  | Gating on `instructions` alone, as wall time drifts between VMs           |

## [04]-[MEASUREMENTS]

`hyperfine` 2 collects every gated metric, and each budget follows `Policy`:

| [INDEX] | [METRIC]                        | [SOURCE]                              | [SCOPE]                      | [UNIT]  | [BUDGET]       |
| :-----: | :------------------------------ | :------------------------------------ | :--------------------------- | :------ | :------------- |
|  [01]   | `time_wall_clock`               | Monotonic clock around spawn and wait | Process tree                 | `s`     | `latency`      |
|  [02]   | `time_cpu`                      | `wait4` user plus system time         | Process and reaped children  | `s`     | `latency`      |
|  [03]   | `memory_peak_resident`          | `wait4` `ru_maxrss`                   | Largest of process, children | `bytes` | `ceiling`      |
|  [04]   | `instructions`                  | `proc_pid_rusage` v4 on `darwin`      | Direct child alone           | `count` | `instructions` |
|  [05]   | `instructions`                  | `perf_event_open` on `linux`          | Process tree, user mode      | `count` | `instructions` |
|  [06]   | `cpu_cycles`                    | Same source as instructions           | Same as instructions         | `count` | `latency`      |
|  [07]   | `cache_misses`, `branch_misses` | `perf_event_open` on `linux`          | Process tree, user mode      | `count` | `latency`      |

Scope rules:
- Counters on macOS cover the spawned process, so `sh -c 'jq ...'` reports shell instructions while CPU time and peak RSS include jq
- Rows that spawn a child (`uv run` starts Python as a child) get a second row running the child directly, so counters attribute work
- Counters on Linux inherit into children and exclude kernel time, readable with `perf_event_paranoid` at 2 or below
- Docker's default seccomp profile refuses `perf_event_open` without `CAP_PERFMON`, so containers lose every counter row
- Shell calibration corrects time alone, so a row needing a shell gates time and leaves counters as diagnostics
- `time_user` and `time_system` stay out of `Suite` metrics, as `time_cpu` holds their sum

Measurements outside the gate:
- `/usr/bin/time -l <cmd>` prints `peak memory footprint`, the figure memory pressure and jetsam read, for the direct process alone
- `perf stat -e instructions:u,cycles:u,L1-dcache-load-misses:u -r 10 <cmd>` reads events hyperfine lacks, with multiplexing shares
- `python -X importtime -c 'import <module>'` attributes Python startup per module, written by profile mode beside the export
- `zsh-bench --iters 16` reads interactive zsh latencies through a virtual terminal, the measurement Forge owns for shell init
- `strace -c -f` or `dtruss -c` counts forks and syscalls, as fork avoidance in Bash is structural and needs a count, not a timing

## [05]-[INTEGRATION]

Each project's `package.json` declares `bench` with `nx:run-commands`, as `@rasm/bench-nx` does:
- Options: `command: node {projectRoot}/cli.ts`, `cache: false`, `parallelism: false`
- Configurations: `update` (`--mode=update`), `profile` (`--mode=profile`), `smoke` (`--mode=smoke`)
- `dependsOn` names builds of measured commands (`{ "projects": ["derang"], "target": "build" }` style rows) beside `"..."`
- Tags: `bench:headless`, with `metadata.technologies` naming the measured toolchain

| [INDEX] | [RUN]                           | [EFFECT]                                                        | [RECORDS]                |
| :-----: | :------------------------------ | :-------------------------------------------------------------- | :----------------------- |
|  [01]   | `nx bench <project>`            | Oracle run, 3 rounds of fixed runs, comparison per metric       | Ledger rows              |
|  [02]   | `nx bench <project> -c smoke`   | Each row once with `--runs=1` and its oracle, no gate           | Nothing                  |
|  [03]   | `nx bench <project> -c update`  | Measured suite recorded as baseline through the ratchet         | Baseline                 |
|  [04]   | `nx bench <project> -c profile` | One run per row with `-X importtime` or `perf record` artifacts | Profiles in `.artifacts` |

Raw samples reach the ledger through one path:
1. `hyperfine --export-json=-` writes schema version 2, which `Hyperfine.entries` decodes, refusing any other `schema_version`
2. Each result becomes one `Suite` benchmark named by its `name`, and each metric of the `[04]` table one series of per-run samples
3. Driver rounds merge into `rounds`, and a round whose metric set differs fails the suite
4. `BenchGate.open({ ecosystem: 'shell', suite: <domain>, ... })` validates and compares, appending `DecisionRow` rows to the ledger
5. Baseline metrics missing from a candidate fail as missing coverage, so baselines stay per `<platform>-<arch>`

Thresholds take `@rasm/bench-nx` values (`cli.ts` `THRESHOLDS`), the same process-level regime:

| [INDEX] | [THRESHOLD]                | [VALUE]   |
| :-----: | :------------------------- | :-------- |
|  [01]   | `alpha`                    | 0.05      |
|  [02]   | `minDeltaRatio`            | 0.08      |
|  [03]   | `instructionMinDeltaRatio` | 0.01      |
|  [04]   | `noiseFloorNs`             | 1,000,000 |
|  [05]   | `tailRatio`                | 0.15      |
|  [06]   | `allocTolerance`           | 0.05      |
|  [07]   | `allocToleranceBytes`      | 4,194,304 |

Hosts:
- Owner's arm64 Mac runs gated `bench` on affected `bench:headless` projects and records the ledger, as the Python and TypeScript specs add
- Linux CI rows run `bench -c smoke`, so oracles and inputs stay valid on every push, and gate `instructions` alone on a host whose counters read
- Shell suites need no `bench:host` tag: every measured command runs without an application process

## [06]-[PATTERNS]

Scan rows hold a generated input per size from `--setup`, the CI planner's real call, and one name per expansion. `<rasm>` is the workspace root and `plan.json` holds one CI matrix row's `projects` value:

```bash
hyperfine -N --warmup 3 --runs 10 --export-json=- \
    -L copies 1,4,16 \
    --setup "jq -c --argjson k {copies} -f inputs/graph.jq inputs/graph.json >graph-{copies}.json" \
    --env "NX_PLAN='$(<inputs/plan-typescript.json)' RUNNER_OS=Linux RUNNER_TEMP=/tmp" \
    --command-name 'ci/runs/copies={copies}' \
    "jq -r -L <rasm>/.github --slurpfile affected affected-{copies}.json 'include \"ci\"; runs(\$ENV.NX_PLAN | fromjson; \$affected[0].affected | keys_unsorted; \"\")' graph-{copies}.json"
```

`graph.jq` scales a graph snapshot by copies with renamed projects, its paths named once:

```jq
def renamed($i): (.name, .data.name) |= "\(.)-\($i)";
.graph.nodes |= ([to_entries[].value] as $nodes | reduce (range($k) as $i | $nodes[] | renamed($i)) as $n ({}; setpath([$n.name]; $n)))
```

Scaling exponents between adjacent sizes read from the export, pairs as `transpose` over shifted slices:

```jq
[.results[] | {n: (.parameters.copies.value | tonumber), i: .summary.instructions.median}]
| sort_by(.n)
| [.[:-1], .[1:]] | transpose
| map({from: .[0].n, to: .[1].n, exponent: ((.[1].i / .[0].i | log) / (.[1].n / .[0].n | log))})
```

`Hyperfine` maps a schema 2 export onto `Suite` benchmarks the way `Pytest` does:

```ts
const METRICS = {
    time_wall_clock: { unit: 's', budget: 'latency' },
    time_cpu: { unit: 's', budget: 'latency' },
    memory_peak_resident: { unit: 'bytes', budget: 'ceiling' },
    instructions: { unit: 'count', budget: 'instructions' },
    cpu_cycles: { unit: 'count', budget: 'latency' },
    cache_misses: { unit: 'count', budget: 'latency' },
    branch_misses: { unit: 'count', budget: 'latency' },
} as const;

const HyperfineJson = Schema.fromJsonString(
    Schema.Struct({
        schema_version: Schema.Literal(2),
        results: Schema.NonEmptyArray(
            Schema.Struct({
                name: Schema.NonEmptyString,
                measurements: Schema.NonEmptyArray(Schema.Struct(Record.map(METRICS, () => Schema.optionalKey(Schema.Struct({ value: Schema.Finite }))))),
            }),
        ),
    }),
);

const Hyperfine = {
    entries: (text: string, subject: string) =>
        Schema.decodeEffect(HyperfineJson)(text).pipe(
            Effect.flatMap(({ results }) =>
                Schema.decodeEffect(Suite.fields.benchmarks)(
                    results.map(({ name, measurements }) => ({
                        name,
                        metrics: Record.getSomes(
                            Record.map(METRICS, (meta, metric) =>
                                Option.map(Option.liftPredicate(measurements.flatMap((run) => Array.fromNullishOr(run[metric]?.value)), Array.isReadonlyArrayNonEmpty), (samples) => ({ ...meta, samples })),
                            ),
                        ),
                    })),
                ),
            ),
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)),
        ),
};
```

Engine comparisons separate startup from evaluation and compare output before time, as `jaq`'s `bench.sh` does with its `empty` row and `| length` sink:

```bash
hyperfine -N --warmup 3 --runs 30 -L engine jq,gojq,jaq --command-name 'engine/empty/engine={engine}' '{engine} -n empty'
for engine in jq gojq jaq; do diff <(jq -S . <<<"${ ${engine} -c -f <program> <input>;}") <expected> || echo "${engine}: refused"; done
```

Anti-patterns and their rebuilds:

| [INDEX] | [ANTI_PATTERN]                                          | [REBUILD]                                                                  |
| :-----: | :------------------------------------------------------ | :------------------------------------------------------------------------- |
|  [01]   | One size at today's input                               | `-L` scan over real size and multiples, exponent read between sizes        |
|  [02]   | `bash -c '<cmd>'` around a measured command             | `-N` with the argv, `--setup` or `--prepare` for shell steps               |
|  [03]   | Timing without checking output                          | Oracle run with `--output=<file>` against a specified value                |
|  [04]   | Benchmark of a Bash idiom (`${ ;}` against `$(...)`)    | Fork count from `strace -c -f` or `dtruss`, as the claim is structural     |
|  [05]   | Rows for glue (codegen, signing, release steps)         | No row, as network, compilers, and signing tools own their time            |
|  [06]   | Engine comparison on a program one engine rejects       | Portability check first, refused engines recorded with the missing builtin |
|  [07]   | Wall time gated on a shared CI runner                   | `instructions` alone off the owner's Mac                                   |
|  [08]   | Instructions read through `uv run` or a shebang wrapper | Second row running the interpreter directly                                |
|  [09]   | Live workspace graph as input                           | Committed snapshot, regenerated with a baseline reset                      |
|  [10]   | `extra_info["hyperfine"]` nested in a pytest benchmark  | Row in `@rasm/bench-startup`, decoded by `Hyperfine`                       |
|  [11]   | `--min-runs` with hyperfine's 3 s rule                  | Fixed `--runs`, so baseline and candidate sample counts match              |

## [07]-[TARGETS]

Rasm holds 4 shell scripts and 1 jq module. Scripts are glue, and benchmarks go where a command runs per event or per CI job with Rasm code deciding its cost.

### [07.1]-[STARTUP]

`tests/benchmarks/shell/startup/suites.ts`, suite `startup`, with `<guard>` the hook script and `<env python>` the interpreter `uv python find --script <guard>` prints:

| [INDEX] | [BENCHMARK]                                      | [COMMAND]                           | [ORACLE]                                      |
| :-----: | :----------------------------------------------- | :---------------------------------- | :-------------------------------------------- |
|  [01]   | `foundry/version`                                | `.venv/bin/foundry --version`       | Stdout equals `pyproject.toml` version        |
|  [02]   | `foundry/help`                                   | `.venv/bin/foundry --help`          | Exit 0, all 6 subcommands listed              |
|  [03]   | `derang/initialize`                              | `<dist>/derang`, `initialize.jsonl` | Response `id` 1, `serverInfo` of `Cargo.toml` |
|  [04]   | `derang/tools-list`                              | Same, adding `tools/list`           | Response `id` 2, tools with `inputSchema`     |
|  [05]   | `orchestrate-guard/pre-invocation/runner=uv`     | `uv run --script <guard>`           | `model_<id>.json` holds input model           |
|  [06]   | `orchestrate-guard/pre-invocation/runner=python` | `<env python> -I <guard>`           | Same state file                               |

Reasons and setup:
- `foundry` imports `rasm.cli` eagerly, loading `rasm.telemetry` (`pydantic_settings`, `structlog`, `numpy`) before argument parsing
- `foundry --version` costs about a command start, so rows gate the `lazy` import and lazy command registration of `_cli.py`
- `foundry` rows read `.venv/bin/foundry`, the editable install users run, and profile mode writes `-X importtime` for each
- `derang` starts per agent session over stdio, `initialize` and `tools/list` are the exchange a client waits on, and stdin EOF ends `Hub::stdio`
- `derang` rows build `cargo build --profile dist -p derang` in `--setup`, as target `build` writes a debug binary
- `orchestrate_guard.py` runs on every Antigravity `PreInvocation`, and Python runs as a child of uv, measured by the python row
- Guard rows pass `pre-invocation`, uv adds the hook's `--quiet --locked`, and `--prepare` clears `<scratch>/scratch` for the first-invocation path
- `derang` rows pass `--folder <scratch>` and send `initialize`, `notifications/initialized`, then `tools/list` for row 04
- `rasm.cli` cold import stays with `test_invoked_cold` of the Python spec, and in-process dispatch with its `test_invoked` cases

### [07.2]-[CI]

`tests/benchmarks/shell/ci/suites.ts`, suite `ci`:

| [INDEX] | [BENCHMARK]               | [PROGRAM]                                  | [ORACLE]                                    |
| :-----: | :------------------------ | :----------------------------------------- | :------------------------------------------ |
|  [01]   | `ci/runs/copies={1,4,16}` | `runs($plan; $affected; "")`, scaled graph | `@sh` lines name each eligible project once |

Reasons and inputs:
- `ci.yml` runs `runs` in every matrix row on every push over `nx graph` output, and graph growth is the only input that grows
- `family_presets`, `host_projects`, and `host_benchmarks` are one linear `select` pass each, below parse cost at every size, and take no row
- `runs` builds its task lookup with `INDEX($affected[]; ...)`, which grows quadratically in rows under jq 1.8.2
- `INDEX` over 6,760 and 27,040 rows took 2.3 and 31.1 billion instructions, a `setpath` fold 0.39 and 1.44 billion
- `ci/runs` at copies 16 grows the same way beyond parse, so the scan gates complexity and the rebuild swaps `INDEX` for the fold
- `inputs/graph.json` projects `nx graph --file=stdout` through `pick` onto `name`, `root`, `tags`, `metadata`, and target fields `ci.jq` reads
- `inputs/plan-<row>.json` copies `projects` of the TypeScript and C++ Linux rows of `ci.yml`, and `affected-{copies}.json` marks every task
- Engine rows stay out: `gojq` lacks `keys_unsorted` and `$__loc__`, `jaq` lacks `INDEX`, `trimstr`, `?//`, and `$__loc__`
- `[06]` portability check reruns when either engine runs `ci.jq` unchanged

### [07.3]-[EXCLUDED]

| [INDEX] | [SUBJECT]                                                    | [REASON]                                                             |
| :-----: | :----------------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `libs/typescript/typography/{harfbuzz,icu}/codegen.sh`       | One-off codegen, time in `curl`, `cargo`, and `icu4x-datagen`        |
|  [02]   | `.config/xcode/sign-server.sh`                               | Xcode build phase, time in `codesign` and `plutil`                   |
|  [03]   | `plugins/shared/terminal/hooks/antigravity-session-start.sh` | Once per session, its work in `zellij-agent-resume` and `sqlite3`    |
|  [04]   | Inline `jq` in `release.yml`, `ci.yml` steps                 | Small inputs, cost below process start                               |
|  [05]   | `mcp-muxer`                                                  | HTTP daemon, Rust `ai` suite measures its batches                    |
|  [06]   | `rasad`, `relay`                                             | Socket activation by launchd, Swift owns their start                 |
|  [07]   | `flakenv`, `atuin`, `zellij-agent-resume`, zsh init          | Forge publishes them, Forge's suites hold `zsh-bench` and their rows |
|  [08]   | `hk` steps                                                   | Step selection is a correctness check, linters own their time        |

## [08]-[SOURCES]

Rasm:
- `libs/typescript/developer/nx/benchmark/{gate,policy,suite,sample,pytest}.ts` — gate, verdicts, `Suite` schema, statistics, export reader
- `tests/benchmarks/typescript/nx/{cli,session,suites}.ts` — process harness with hyperfine 2, thresholds, oracles
- `tests/benchmarks/python/libraries/bench_cli_invocation.py` — cold start whose hyperfine JSON `Pytest.entries` drops
- `.github/ci.jq`, `.github/workflows/{ci,host-tests}.yml` — CI planner and its callers
- `products/cli/foundry/_cli.py`, `products/ai/derang/main.rs`, `libs/rust/ai/mcp/shared.rs` — measured commands
- `plugins/antigravity/orchestrate/{hooks.json,hooks/orchestrate_guard.py}` — measured hook
- `docs/functional/{Bash,Jq}.md`, `docs/benchmarks/{python,typescript,rust}.md`

Projects studied:
- `sharkdp/hyperfine` v2.0.0: `src/benchmark/executor.rs`, `src/timer/`, `src/util/randomized_environment_offset.rs`, `CHANGELOG.md`
- `BurntSushi/ripgrep` `benchsuite/benchsuite`: benchmark per corpus and feature, line counts as oracle, `runs/<date>-<host>/raw.csv`
- `sharkdp/fd-benchmarks`: warm and cold cache scripts, `--prepare` cache drops, output diff against `find`, binary A/B export
- `fish-shell/fish-shell` `benchmarks/driver.sh`: `--no-config` interpreter runs, hyperfine A/B of builds, `--print-rusage-self`
- `romkatv/zsh-bench`: pty-driven interactive latencies, perception thresholds, the case against `zsh -lic exit`
- `01mf02/jaq` `bench.sh`, `examples/benches.json`: startup row, sized inputs, `| length` sink, engines side by side
- `itchyny/gojq` `README.md`: differences to jq (key order, missing builtins and flags)
- `starship/starship` `src/print.rs`: `starship timings` per-module durations, the prompt cost source
- `astral-sh/uv` `BENCHMARKS.md`, `scripts/benchmark`: hyperfine wrapper with warm and cold cases, `--prepare` per tool
- `uutils/coreutils` `src/uu/*/BENCHMARKING.md`: inputs large enough to hide startup, paths named per flag
- `andrewrk/poop` `src/main.zig`: `perf_event` group, peak RSS, no export
